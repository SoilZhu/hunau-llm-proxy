import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:chilleast_core/chilleast_core.dart';

import 'budget_manager.dart';
import 'openai_adapter.dart';
import 'stream_parser.dart';
import 'token_estimator.dart';
import 'tool_models.dart';

class _QueueTimeoutException implements Exception {
  const _QueueTimeoutException();
}

class _AsyncSemaphore {
  _AsyncSemaphore(this.maxConcurrent, {required this.maxQueueWait});

  final int maxConcurrent;
  final Duration maxQueueWait;
  int _active = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  int get active => _active;
  int get queued => _waiters.length;

  Future<T> run<T>(Future<T> Function() action) async {
    if (maxConcurrent <= 0) return action();
    if (_active >= maxConcurrent) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      try {
        await waiter.future.timeout(maxQueueWait);
      } on TimeoutException {
        _waiters.remove(waiter);
        throw const _QueueTimeoutException();
      }
    }
    _active++;
    try {
      return await action();
    } finally {
      _active--;
      if (_waiters.isNotEmpty) {
        _waiters.removeFirst().complete();
      }
    }
  }
}

/// Result of executing one upstream request through [UnifiedStreamParser]
/// with pre-header empty-stream/error retries.
class _ExecutionOutcome {
  _ExecutionOutcome({
    required this.committed,
    required this.finishReason,
    required this.retries,
    required this.ttftMs,
    required this.reasoningLength,
    required this.contentLength,
    required this.toolCallCount,
    required this.error,
    required this.clientClosed,
  });

  final bool committed;
  final String finishReason;
  final int retries;
  final int? ttftMs;
  final int reasoningLength;
  final int contentLength;
  final int toolCallCount;
  final MappedUpstreamError? error;
  final bool clientClosed;
}

/// Modern, pure-Dart OpenAI-compatible HTTP gateway over HUNAU's Dify-backed
/// [DeepSeekGateway].
///
/// Key robustness features:
/// - Hard character budgeting via [ContextBudgetManager]
/// - Single-pass streaming state machine via [UnifiedStreamParser]
/// - Pre-header buffering & jittered retry before committing SSE `200 OK`
/// - Real HTTP `429`/`401`/`504`/`502` error semantics on upstream failure
/// - Immediate client-disconnect cancellation & bounded concurrency backpressure
class DeepSeekOpenAiProxyServer {
  DeepSeekOpenAiProxyServer({
    required this.gateway,
    this.proxyController,
    this.host = '127.0.0.1',
    this.port = 8787,
    this.apiKey,
    this.splitThinkTags = true,
    bool toolEmulationEnabled = true,
    this.maxConcurrentRequests = 4,
    this.maxQueueWait = const Duration(seconds: 30),
    int maxQueryChars = 58000,
    int maxSingleToolResultChars = 8000,
    this.maxEmptyRetries = 2,
    this.maxContinuations = 5,
    this.retryBaseDelay = const Duration(milliseconds: 200),
    ConversationMode conversationMode = ConversationMode.reuse,
    this.logger,
  })  : _budgetConfig = ContextBudgetConfig(
          maxQueryChars: maxQueryChars,
          maxSingleToolResultChars: maxSingleToolResultChars,
        ),
        adapter = OpenAiAdapter(
          conversationMode: conversationMode,
          toolEmulationEnabled: toolEmulationEnabled,
          budgetConfig: ContextBudgetConfig(
            maxQueryChars: maxQueryChars,
            maxSingleToolResultChars: maxSingleToolResultChars,
          ),
        ),
        _semaphore = _AsyncSemaphore(
          maxConcurrentRequests,
          maxQueueWait: maxQueueWait,
        );

  final DeepSeekGateway gateway;
  final WebVpnProxyController? proxyController;
  final String host;
  final int port;
  final String? apiKey;
  final bool splitThinkTags;
  final int maxConcurrentRequests;
  final Duration maxQueueWait;
  final int maxEmptyRetries;
  final int maxContinuations;
  final Duration retryBaseDelay;
  final ContextBudgetConfig _budgetConfig;
  final OpenAiAdapter adapter;
  final CampusLogger? logger;
  final _AsyncSemaphore _semaphore;
  final Random _rng = Random();

  HttpServer? _server;
  int _requestCounter = 0;

  bool get isRunning => _server != null;
  int get boundPort => _server?.port ?? port;
  InternetAddress? get boundAddress => _server?.address;
  int get activeRequests => _semaphore.active;
  int get queuedRequests => _semaphore.queued;
  int get cachedConversations => adapter.cachedConversationCount;

  void clearConversationCache() => adapter.clearConversationCache();

  Future<HttpServer> start() async {
    if (_server != null) return _server!;
    final server = await HttpServer.bind(host, port);
    _server = server;
    unawaited(_serveLoop(server));
    return server;
  }

  Future<void> close({bool force = false}) async {
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: force);
    }
  }

  Future<void> _serveLoop(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handleRequest(request));
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    _applyCorsHeaders(request.response);

    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    final path = request.uri.path;
    try {
      if (path == '/health' && request.method == 'GET') {
        await _writeJson(request.response, HttpStatus.ok, {
          'status': 'ok',
          'model': OpenAiAdapter.defaultModelId,
          'proxy_mode': proxyController?.mode.storageValue ?? 'unknown',
          'webvpn_active': proxyController?.isWebVpnActive ?? false,
          'tool_emulation': adapter.toolEmulationEnabled,
          'max_concurrency': maxConcurrentRequests,
          'active_requests': _semaphore.active,
          'queued_requests': _semaphore.queued,
          'max_query_chars': _budgetConfig.maxQueryChars,
          'max_empty_retries': maxEmptyRetries,
        });
        return;
      }

      if (!_isAuthorized(request)) {
        await _writeJson(
          request.response,
          HttpStatus.unauthorized,
          OpenAiAdapter.buildErrorResponse(
            'Invalid or missing API key.',
            type: 'invalid_request_error',
            code: 'invalid_api_key',
          ),
        );
        return;
      }

      if ((path == '/v1/models' || path == '/models') &&
          request.method == 'GET') {
        await _writeJson(
          request.response,
          HttpStatus.ok,
          adapter.buildModelsResponse(),
        );
        return;
      }

      if ((path.startsWith('/v1/models/') || path.startsWith('/models/')) &&
          request.method == 'GET') {
        final modelId = Uri.decodeComponent(
          path.startsWith('/v1/models/')
              ? path.substring('/v1/models/'.length)
              : path.substring('/models/'.length),
        ).trim();
        final modelObj = adapter.findModelById(modelId);
        if (modelObj == null) {
          await _writeJson(
            request.response,
            HttpStatus.notFound,
            OpenAiAdapter.buildErrorResponse(
              "The model '$modelId' does not exist.",
              type: 'invalid_request_error',
              code: 'model_not_found',
            ),
          );
        } else {
          await _writeJson(request.response, HttpStatus.ok, modelObj);
        }
        return;
      }

      if ((path == '/v1/chat/completions' || path == '/chat/completions') &&
          request.method == 'POST') {
        try {
          await _semaphore.run(() => _handleChatCompletions(request));
        } on _QueueTimeoutException {
          await _writeJson(
            request.response,
            HttpStatus.tooManyRequests,
            OpenAiAdapter.buildErrorResponse(
              'Proxy concurrency queue timed out; try again shortly.',
              type: 'rate_limit_error',
              code: 'queue_timeout',
            ),
          );
        }
        return;
      }

      await _writeJson(
        request.response,
        HttpStatus.notFound,
        OpenAiAdapter.buildErrorResponse(
          'Not found: ${request.method} $path',
          type: 'invalid_request_error',
          code: 'not_found',
        ),
      );
    } catch (e, st) {
      logger?.call(CampusLogLevel.error, 'Proxy error on $path: $e\n$st');
      try {
        await _writeJson(
          request.response,
          HttpStatus.internalServerError,
          OpenAiAdapter.buildErrorResponse(e.toString()),
        );
      } catch (_) {
        // Response may already be committed or closed.
      }
    }
  }

  Future<void> _handleChatCompletions(HttpRequest request) async {
    final rawBody = await utf8.decoder.bind(request).join();
    Map<String, dynamic> decoded;
    try {
      final parsed = jsonDecode(rawBody);
      if (parsed is! Map) {
        throw const FormatException('Request body must be a JSON object.');
      }
      decoded = Map<String, dynamic>.from(parsed);
    } catch (e) {
      await _writeJson(
        request.response,
        HttpStatus.badRequest,
        OpenAiAdapter.buildErrorResponse(
          'Invalid JSON body: $e',
          type: 'invalid_request_error',
        ),
      );
      return;
    }

    OpenAiChatRequest chatRequest;
    try {
      chatRequest = OpenAiChatRequest.fromJson(decoded);
    } on UnsupportedModalityException catch (e) {
      await _writeJson(
        request.response,
        HttpStatus.badRequest,
        OpenAiAdapter.buildErrorResponse(
          e.message,
          type: 'invalid_request_error',
          code: 'unsupported_modality',
        ),
      );
      return;
    } on FormatException catch (e) {
      await _writeJson(
        request.response,
        HttpStatus.badRequest,
        OpenAiAdapter.buildErrorResponse(
          e.message,
          type: 'invalid_request_error',
        ),
      );
      return;
    }

    final explicitConvId = request.headers.value('x-conversation-id')?.trim();
    final call = adapter.prepareCall(
      chatRequest,
      explicitConversationId:
          explicitConvId != null && explicitConvId.isNotEmpty
              ? explicitConvId
              : null,
    );

    final completionId = _nextCompletionId();
    final created = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final sw = Stopwatch()..start();
    final route = proxyController?.isWebVpnActive == true ? 'webvpn' : 'direct';

    request.response.headers
      ..set('x-request-id', completionId)
      ..set('openai-model', chatRequest.model);

    logger?.call(
      CampusLogLevel.info,
      '[$completionId] -> model=${chatRequest.model} stream=${chatRequest.stream} '
      'route=$route reused=${call.reusedConversation} msgs=${chatRequest.messages.length} '
      'tools=${chatRequest.tools.length} budget(${call.breakdown.toLogString()})',
    );

    final outcome = chatRequest.stream
        ? await _handleStreaming(
            request: request,
            chatRequest: chatRequest,
            call: call,
            completionId: completionId,
            created: created,
            stopwatch: sw,
          )
        : await _handleNonStreaming(
            request: request,
            chatRequest: chatRequest,
            call: call,
            completionId: completionId,
            created: created,
            stopwatch: sw,
          );

    final level = outcome.error != null
        ? CampusLogLevel.warning
        : CampusLogLevel.info;
    logger?.call(
      level,
      '[$completionId] <- ${chatRequest.stream ? 'stream' : 'json'} '
      'route=$route ttft=${outcome.ttftMs ?? -1}ms total=${sw.elapsedMilliseconds}ms '
      'retries=${outcome.retries} reasoning=${outcome.reasoningLength} '
      'content=${outcome.contentLength} tools=${outcome.toolCallCount} '
      'finish=${outcome.finishReason} closed=${outcome.clientClosed}'
      '${outcome.error != null ? ' err=${outcome.error!.statusCode}:${outcome.error!.code}' : ''}',
    );
  }

  Future<_ExecutionOutcome> _handleNonStreaming({
    required HttpRequest request,
    required OpenAiChatRequest chatRequest,
    required PreparedDifyCall call,
    required String completionId,
    required int created,
    required Stopwatch stopwatch,
  }) async {
    var retries = 0;
    int? ttftMs;
    MappedUpstreamError? lastError;

    while (true) {
      final parser = UnifiedStreamParser(
        splitThinkTags: splitThinkTags,
        toolEmulationEnabled:
            adapter.toolEmulationEnabled && chatRequest.hasActiveTools,
        tools: chatRequest.tools,
        stopSequences: chatRequest.stop,
      );

      final reasoning = StringBuffer();
      final content = StringBuffer();
      final toolCalls = <OpenAiToolCall>[];
      var conversationId = call.conversationId;
      String? messageId;
      var lastTaskId = '';
      var truncated = false;
      var truncatedTail = '';
      var continuations = 0;
      MappedUpstreamError? attemptError;

      void consume(List<ParsedStreamEvent> parsed) {
        for (final ev in parsed) {
          switch (ev.kind) {
            case ParsedEventKind.reasoning:
              ttftMs ??= stopwatch.elapsedMilliseconds;
              reasoning.write(ev.text);
            case ParsedEventKind.content:
              ttftMs ??= stopwatch.elapsedMilliseconds;
              content.write(ev.text);
            case ParsedEventKind.toolCall:
              ttftMs ??= stopwatch.elapsedMilliseconds;
              toolCalls.add(ev.toolCall!);
            case ParsedEventKind.invalidToolCall:
              logger?.call(
                CampusLogLevel.warning,
                '[$completionId] invalid tool_call: ${ev.detail}',
              );
              if (ev.text.isNotEmpty) {
                ttftMs ??= stopwatch.elapsedMilliseconds;
                content.write(ev.text);
              }
            case ParsedEventKind.truncatedToolCall:
              truncated = true;
              truncatedTail = ev.text;
              logger?.call(
                CampusLogLevel.warning,
                '[$completionId] ${ev.detail}',
              );
            case ParsedEventKind.stopped:
              if (lastTaskId.isNotEmpty) {
                unawaited(
                  gateway.stopMessage(taskId: lastTaskId).catchError((_) {}),
                );
              }
          }
        }
      }

      await for (final event in gateway.sendMessageStream(
        query: call.query,
        conversationId: call.conversationId,
        parentMessageId: call.parentMessageId,
      )) {
        if (event.conversationId.isNotEmpty) {
          conversationId = event.conversationId;
        }
        if (event.messageId.isNotEmpty) messageId = event.messageId;
        if (event.taskId.isNotEmpty) lastTaskId = event.taskId;

        if (event.type == DeepSeekStreamEventType.messageDelta) {
          consume(parser.push(event.answerDelta));
          if (parser.isStopped) break;
        } else if (event.type == DeepSeekStreamEventType.error) {
          attemptError = OpenAiAdapter.mapUpstreamError(
            event.errorMessage ?? 'Upstream DeepSeek error.',
          );
          break;
        }
      }

      if (attemptError == null && !parser.isStopped) {
        consume(parser.flush());
      }

      if (truncated &&
          truncatedTail.isNotEmpty &&
          conversationId.isNotEmpty &&
          maxContinuations > 0 &&
          attemptError == null) {
        final stitched = await _continueTruncatedToolCall(
          completionId: completionId,
          initialTail: truncatedTail,
          conversationId: conversationId,
          parentMessageId: messageId,
          tools: chatRequest.tools,
          onMeta: (conv, msg) {
            if (conv.isNotEmpty) conversationId = conv;
            if (msg.isNotEmpty) messageId = msg;
          },
          isCancelled: () => false,
        );
        continuations = stitched.attempts;
        if (stitched.toolCalls.isNotEmpty) {
          toolCalls.addAll(stitched.toolCalls);
          truncated = false;
          logger?.call(
            CampusLogLevel.info,
            '[$completionId] stitched truncated <tool_call> in $continuations continuation(s)',
          );
        }
      }

      final empty = reasoning.isEmpty &&
          content.isEmpty &&
          toolCalls.isEmpty &&
          !truncated;
      final retryableError =
          attemptError != null && attemptError.statusCode >= 500;

      if ((empty || retryableError) && retries < maxEmptyRetries) {
        retries++;
        lastError = attemptError;
        await _backoffDelay(retries);
        continue;
      }

      if (attemptError != null) {
        await _writeJson(
          request.response,
          attemptError.statusCode,
          OpenAiAdapter.buildErrorResponse(
            attemptError.message,
            type: attemptError.type,
            code: attemptError.code,
          ),
        );
        return _ExecutionOutcome(
          committed: true,
          finishReason: 'error',
          retries: retries,
          ttftMs: ttftMs,
          reasoningLength: reasoning.length,
          contentLength: content.length,
          toolCallCount: toolCalls.length,
          error: attemptError,
          clientClosed: false,
        );
      }

      if (empty) {
        final err = lastError ??
            const MappedUpstreamError(
              statusCode: 502,
              type: 'upstream_error',
              code: 'empty_upstream_response',
              message:
                  'Upstream DeepSeek returned an empty response after retries.',
            );
        await _writeJson(
          request.response,
          err.statusCode,
          OpenAiAdapter.buildErrorResponse(
            err.message,
            type: err.type,
            code: err.code,
          ),
        );
        return _ExecutionOutcome(
          committed: true,
          finishReason: 'error',
          retries: retries,
          ttftMs: ttftMs,
          reasoningLength: 0,
          contentLength: 0,
          toolCallCount: 0,
          error: err,
          clientClosed: false,
        );
      }

      var outContent = content.toString();
      if (chatRequest.wantsJsonOutput && toolCalls.isEmpty) {
        outContent = stripMarkdownCodeFence(outContent);
      }
      final finishReason = truncated
          ? 'length'
          : (toolCalls.isNotEmpty ? 'tool_calls' : 'stop');

      adapter.recordCompletion(
        call: call,
        conversationId: conversationId,
        messageId: messageId,
        assistantContent: outContent,
        toolCalls: toolCalls,
      );

      request.response.headers
          .set('openai-processing-ms', '${stopwatch.elapsedMilliseconds}');
      await _writeJson(
        request.response,
        HttpStatus.ok,
        OpenAiAdapter.buildCompletionResponse(
          id: completionId,
          created: created,
          model: chatRequest.model,
          content: outContent,
          reasoningContent: reasoning.toString(),
          toolCalls: toolCalls,
          promptText: call.fullPromptText,
          finishReason: finishReason,
        ),
      );

      return _ExecutionOutcome(
        committed: true,
        finishReason: finishReason,
        retries: retries,
        ttftMs: ttftMs,
        reasoningLength: reasoning.length,
        contentLength: outContent.length,
        toolCallCount: toolCalls.length,
        error: null,
        clientClosed: false,
      );
    }
  }

  Future<_ExecutionOutcome> _handleStreaming({
    required HttpRequest request,
    required OpenAiChatRequest chatRequest,
    required PreparedDifyCall call,
    required String completionId,
    required int created,
    required Stopwatch stopwatch,
  }) async {
    final response = request.response;
    var headersCommitted = false;
    var sentRole = false;
    var clientClosed = false;
    var stopSent = false;
    var lastTaskId = '';
    var retries = 0;
    int? ttftMs;
    StreamSubscription<DeepSeekStreamEvent>? subscription;
    final doneCompleter = Completer<void>();

    void triggerUpstreamStop() {
      if (stopSent || lastTaskId.isEmpty) return;
      stopSent = true;
      unawaited(gateway.stopMessage(taskId: lastTaskId).catchError((_) {}));
    }

    unawaited(
      response.done.then((_) {
        if (!doneCompleter.isCompleted) {
          clientClosed = true;
          triggerUpstreamStop();
          unawaited(subscription?.cancel());
          doneCompleter.complete();
        }
      }).catchError((_) {
        if (!doneCompleter.isCompleted) {
          clientClosed = true;
          triggerUpstreamStop();
          unawaited(subscription?.cancel());
          doneCompleter.complete();
        }
      }),
    );

    void commitSseHeaders() {
      if (headersCommitted || clientClosed) return;
      headersCommitted = true;
      response.statusCode = HttpStatus.ok;
      response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      response.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
      response.headers.set('X-Accel-Buffering', 'no');
      response.bufferOutput = false;
    }

    Future<bool> writeSseData(Object payload) async {
      if (clientClosed) return false;
      commitSseHeaders();
      try {
        final encoded = payload is String ? payload : jsonEncode(payload);
        response.write('data: $encoded\n\n');
        await response.flush();
        return true;
      } catch (_) {
        clientClosed = true;
        triggerUpstreamStop();
        return false;
      }
    }

    Future<void> ensureRoleChunk() async {
      if (sentRole || clientClosed) return;
      sentRole = true;
      await writeSseData(
        OpenAiAdapter.buildChunkResponse(
          id: completionId,
          created: created,
          model: chatRequest.model,
          delta: {'role': 'assistant'},
        ),
      );
    }

    final reasoningAcc = StringBuffer();
    final contentAcc = StringBuffer();
    final toolCallsAcc = <OpenAiToolCall>[];
    var conversationId = call.conversationId;
    String? messageId;
    var truncated = false;
    var truncatedTail = '';
    MappedUpstreamError? finalError;

    try {
      while (!clientClosed) {
        final parser = UnifiedStreamParser(
          splitThinkTags: splitThinkTags,
          toolEmulationEnabled:
              adapter.toolEmulationEnabled && chatRequest.hasActiveTools,
          tools: chatRequest.tools,
          stopSequences: chatRequest.stop,
        );
        MappedUpstreamError? attemptError;

        Future<void> emitParsed(List<ParsedStreamEvent> parsed) async {
          for (final ev in parsed) {
            if (clientClosed) return;
            switch (ev.kind) {
              case ParsedEventKind.reasoning:
                ttftMs ??= stopwatch.elapsedMilliseconds;
                await ensureRoleChunk();
                reasoningAcc.write(ev.text);
                await writeSseData(
                  OpenAiAdapter.buildChunkResponse(
                    id: completionId,
                    created: created,
                    model: chatRequest.model,
                    delta: {'reasoning_content': ev.text},
                  ),
                );
              case ParsedEventKind.content:
                ttftMs ??= stopwatch.elapsedMilliseconds;
                await ensureRoleChunk();
                contentAcc.write(ev.text);
                await writeSseData(
                  OpenAiAdapter.buildChunkResponse(
                    id: completionId,
                    created: created,
                    model: chatRequest.model,
                    delta: {'content': ev.text},
                  ),
                );
              case ParsedEventKind.toolCall:
                ttftMs ??= stopwatch.elapsedMilliseconds;
                final tc = ev.toolCall!;
                final idx = toolCallsAcc.length;
                toolCallsAcc.add(tc);
                await ensureRoleChunk();
                await writeSseData(
                  OpenAiAdapter.buildChunkResponse(
                    id: completionId,
                    created: created,
                    model: chatRequest.model,
                    delta: {
                      'tool_calls': [tc.toStreamDeltaJson(idx)],
                    },
                  ),
                );
              case ParsedEventKind.invalidToolCall:
                logger?.call(
                  CampusLogLevel.warning,
                  '[$completionId] invalid tool_call: ${ev.detail}',
                );
                if (ev.text.isNotEmpty) {
                  ttftMs ??= stopwatch.elapsedMilliseconds;
                  await ensureRoleChunk();
                  contentAcc.write(ev.text);
                  await writeSseData(
                    OpenAiAdapter.buildChunkResponse(
                      id: completionId,
                      created: created,
                      model: chatRequest.model,
                      delta: {'content': ev.text},
                    ),
                  );
                }
              case ParsedEventKind.truncatedToolCall:
                truncated = true;
                truncatedTail = ev.text;
                logger?.call(
                  CampusLogLevel.warning,
                  '[$completionId] ${ev.detail}',
                );
              case ParsedEventKind.stopped:
                triggerUpstreamStop();
            }
          }
        }

        final queue = StreamController<DeepSeekStreamEvent>();
        subscription = gateway
            .sendMessageStream(
              query: call.query,
              conversationId: call.conversationId,
              parentMessageId: call.parentMessageId,
            )
            .listen(
              queue.add,
              onError: queue.addError,
              onDone: queue.close,
              cancelOnError: false,
            );

        await for (final event in queue.stream) {
          if (event.conversationId.isNotEmpty) {
            conversationId = event.conversationId;
          }
          if (event.messageId.isNotEmpty) messageId = event.messageId;
          if (event.taskId.isNotEmpty) lastTaskId = event.taskId;

          if (clientClosed) {
            triggerUpstreamStop();
            break;
          }

          if (event.type == DeepSeekStreamEventType.messageDelta) {
            await emitParsed(parser.push(event.answerDelta));
            if (parser.isStopped) {
              await subscription.cancel();
              break;
            }
          } else if (event.type == DeepSeekStreamEventType.error) {
            attemptError = OpenAiAdapter.mapUpstreamError(
              event.errorMessage ?? 'Upstream DeepSeek error.',
            );
            break;
          }
        }

        await subscription.cancel();
        subscription = null;

        if (attemptError == null && !parser.isStopped && !clientClosed) {
          await emitParsed(parser.flush());
        }

        if (truncated &&
            truncatedTail.isNotEmpty &&
            conversationId.isNotEmpty &&
            maxContinuations > 0 &&
            attemptError == null &&
            !clientClosed) {
          final stitched = await _continueTruncatedToolCall(
            completionId: completionId,
            initialTail: truncatedTail,
            conversationId: conversationId,
            parentMessageId: messageId,
            tools: chatRequest.tools,
            onMeta: (conv, msg) {
              if (conv.isNotEmpty) conversationId = conv;
              if (msg.isNotEmpty) messageId = msg;
            },
            isCancelled: () => clientClosed,
          );
          if (stitched.toolCalls.isNotEmpty && !clientClosed) {
            await emitParsed(
              stitched.toolCalls.map(ParsedStreamEvent.toolCall).toList(),
            );
            truncated = false;
            truncatedTail = '';
            logger?.call(
              CampusLogLevel.info,
              '[$completionId] stitched truncated <tool_call> in ${stitched.attempts} continuation(s)',
            );
          }
        }

        final empty = !sentRole && !truncated;
        final retryableError =
            attemptError != null && attemptError.statusCode >= 500;

        // Retry transparently ONLY when we haven't committed SSE headers yet.
        if (!headersCommitted &&
            !clientClosed &&
            (empty || retryableError) &&
            retries < maxEmptyRetries) {
          retries++;
          finalError = attemptError;
          await _backoffDelay(retries);
          continue;
        }

        if (attemptError != null) {
          finalError = attemptError;
          if (!headersCommitted && !clientClosed) {
            await _writeJson(
              response,
              attemptError.statusCode,
              OpenAiAdapter.buildErrorResponse(
                attemptError.message,
                type: attemptError.type,
                code: attemptError.code,
              ),
            );
            return _ExecutionOutcome(
              committed: true,
              finishReason: 'error',
              retries: retries,
              ttftMs: ttftMs,
              reasoningLength: 0,
              contentLength: 0,
              toolCallCount: 0,
              error: attemptError,
              clientClosed: false,
            );
          }
          if (!clientClosed) {
            await writeSseData(
              OpenAiAdapter.buildErrorResponse(
                attemptError.message,
                type: attemptError.type,
                code: attemptError.code,
              ),
            );
            await writeSseData('[DONE]');
          }
          break;
        }

        if (empty && !clientClosed) {
          final err = finalError ??
              const MappedUpstreamError(
                statusCode: 502,
                type: 'upstream_error',
                code: 'empty_upstream_response',
                message:
                    'Upstream DeepSeek returned an empty response after retries.',
              );
          finalError = err;
          await _writeJson(
            response,
            err.statusCode,
            OpenAiAdapter.buildErrorResponse(
              err.message,
              type: err.type,
              code: err.code,
            ),
          );
          return _ExecutionOutcome(
            committed: true,
            finishReason: 'error',
            retries: retries,
            ttftMs: ttftMs,
            reasoningLength: 0,
            contentLength: 0,
            toolCallCount: 0,
            error: err,
            clientClosed: false,
          );
        }

        break;
      }

      final finishReason = truncated
          ? 'length'
          : (toolCallsAcc.isNotEmpty ? 'tool_calls' : 'stop');

      if (!clientClosed && finalError == null) {
        adapter.recordCompletion(
          call: call,
          conversationId: conversationId,
          messageId: messageId,
          assistantContent: contentAcc.toString(),
          toolCalls: toolCallsAcc,
        );

        await writeSseData(
          OpenAiAdapter.buildChunkResponse(
            id: completionId,
            created: created,
            model: chatRequest.model,
            finishReason: finishReason,
          ),
        );

        if (chatRequest.includeUsage) {
          final completionBuf = StringBuffer()
            ..write(reasoningAcc)
            ..write(contentAcc);
          for (final tc in toolCallsAcc) {
            completionBuf.write(tc.name);
            completionBuf.write(tc.argumentsJson);
          }
          await writeSseData(
            OpenAiAdapter.buildChunkResponse(
              id: completionId,
              created: created,
              model: chatRequest.model,
              usage: TokenEstimator.estimateUsage(
                prompt: call.fullPromptText,
                completion: completionBuf.toString(),
              ),
            ),
          );
        }

        await writeSseData('[DONE]');
      }

      return _ExecutionOutcome(
        committed: headersCommitted,
        finishReason: finalError != null ? 'error' : finishReason,
        retries: retries,
        ttftMs: ttftMs,
        reasoningLength: reasoningAcc.length,
        contentLength: contentAcc.length,
        toolCallCount: toolCallsAcc.length,
        error: finalError,
        clientClosed: clientClosed,
      );
    } finally {
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
      await subscription?.cancel();
      try {
        await response.close();
      } catch (_) {
        // Ignore if already closed.
      }
    }
  }

  Future<({List<OpenAiToolCall> toolCalls, int attempts})>
      _continueTruncatedToolCall({
    required String completionId,
    required String initialTail,
    required String conversationId,
    required String? parentMessageId,
    required List<OpenAiTool> tools,
    required void Function(String convId, String msgId) onMeta,
    required bool Function() isCancelled,
  }) async {
    var tail = initialTail;
    var currentConvId = conversationId;
    var currentMsgId = parentMessageId;
    var attempts = 0;

    while (attempts < maxContinuations && !isCancelled()) {
      attempts++;
      final anchorStart = tail.length > 100 ? tail.length - 100 : 0;
      final anchor = tail.substring(anchorStart);
      final prompt =
          'Your previous response was cut off inside <tool_call>.\n'
          'Continue STRICTLY from the very next character after this exact suffix '
          '(do NOT repeat the suffix, do NOT add explanations or markdown fences), '
          'and complete the JSON object plus </tool_call>:\n'
          '$anchor';

      logger?.call(
        CampusLogLevel.info,
        '[$completionId] continuing truncated <tool_call> ($attempts/$maxContinuations, tailLen=${tail.length})',
      );

      final chunkBuf = StringBuffer();
      await for (final event in gateway.sendMessageStream(
        query: prompt,
        conversationId: currentConvId,
        parentMessageId: currentMsgId,
      )) {
        if (isCancelled()) break;
        if (event.conversationId.isNotEmpty) {
          currentConvId = event.conversationId;
        }
        if (event.messageId.isNotEmpty) {
          currentMsgId = event.messageId;
        }
        onMeta(currentConvId, currentMsgId ?? '');
        if (event.type == DeepSeekStreamEventType.messageDelta) {
          chunkBuf.write(event.answerDelta);
        } else if (event.type == DeepSeekStreamEventType.error) {
          break;
        }
      }

      if (chunkBuf.isEmpty || isCancelled()) break;
      tail = UnifiedStreamParser.stitchContinuation(tail, chunkBuf.toString());

      final recheck = UnifiedStreamParser(
        splitThinkTags: false,
        toolEmulationEnabled: true,
        tools: tools,
      );
      final parsed = <ParsedStreamEvent>[
        ...recheck.push('<tool_call>$tail'),
        ...recheck.flush(),
      ];
      final validCalls = parsed
          .where((e) => e.kind == ParsedEventKind.toolCall)
          .map((e) => e.toolCall!)
          .toList(growable: false);
      if (validCalls.isNotEmpty) {
        return (toolCalls: validCalls, attempts: attempts);
      }

      final stillTruncated =
          parsed.any((e) => e.kind == ParsedEventKind.truncatedToolCall);
      if (!stillTruncated) break;
    }

    return (toolCalls: const <OpenAiToolCall>[], attempts: attempts);
  }

  Future<void> _backoffDelay(int attempt) async {
    final factor = 1 << (attempt - 1).clamp(0, 4);
    final baseMs = retryBaseDelay.inMilliseconds * factor;
    final jitterMs = baseMs > 0 ? _rng.nextInt((baseMs ~/ 4) + 1) : 0;
    await Future<void>.delayed(Duration(milliseconds: baseMs + jitterMs));
  }

  bool _isAuthorized(HttpRequest request) {
    final expected = apiKey;
    if (expected == null || expected.isEmpty) return true;
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == null || !header.startsWith('Bearer ')) return false;
    final token = header.substring(7).trim();
    return token == expected;
  }

  String _nextCompletionId() {
    _requestCounter++;
    final ts = DateTime.now().millisecondsSinceEpoch;
    return 'chatcmpl-$ts-$_requestCounter';
  }

  void _applyCorsHeaders(HttpResponse response) {
    response.headers.set('Access-Control-Allow-Origin', '*');
    response.headers.set(
      'Access-Control-Allow-Headers',
      'Authorization, Content-Type, X-Conversation-Id',
    );
    response.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  }

  Future<void> _writeJson(
    HttpResponse response,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }
}
