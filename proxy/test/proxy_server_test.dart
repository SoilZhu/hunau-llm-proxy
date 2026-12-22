import 'dart:convert';
import 'dart:io';

import 'package:chilleast_core/chilleast_core.dart';
import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:test/test.dart';

class _FakeDeepSeekGateway implements DeepSeekGateway {
  _FakeDeepSeekGateway(this._events);

  final List<DeepSeekStreamEvent> _events;
  String? lastQuery;
  String? lastConversationId;
  String? stoppedTaskId;

  @override
  Future<String> ensureToken({bool forceRefresh = false}) async => 'fake-token';

  @override
  Future<DeepSeekSiteInfo> fetchSiteInfo() async => const DeepSeekSiteInfo(
        title: 'Fake',
        openingStatement: 'Hi',
      );

  @override
  Future<List<DeepSeekConversation>> listConversations({int limit = 100}) async =>
      const [];

  @override
  Future<List<DeepSeekMessage>> listMessages({
    required String conversationId,
    int limit = 20,
    String lastId = '',
  }) async =>
      const [];

  @override
  Future<DeepSeekConversation> renameConversation({
    required String conversationId,
    required String name,
  }) async =>
      DeepSeekConversation(id: conversationId, name: name);

  @override
  Stream<DeepSeekStreamEvent> sendMessageStream({
    required String query,
    String conversationId = '',
    String? parentMessageId,
  }) async* {
    lastQuery = query;
    lastConversationId = conversationId;
    for (final ev in _events) {
      yield ev;
    }
  }

  @override
  Future<void> stopMessage({required String taskId}) async {
    stoppedTaskId = taskId;
  }
}

class _SequencedDeepSeekGateway extends _FakeDeepSeekGateway {
  _SequencedDeepSeekGateway(this._attempts) : super(const []);

  final List<List<DeepSeekStreamEvent>> _attempts;
  int callCount = 0;

  @override
  Stream<DeepSeekStreamEvent> sendMessageStream({
    required String query,
    String conversationId = '',
    String? parentMessageId,
  }) async* {
    final idx = callCount < _attempts.length ? callCount : _attempts.length - 1;
    callCount++;
    for (final ev in _attempts[idx]) {
      yield ev;
    }
  }
}

void main() {
  group('DeepSeekOpenAiProxyServer', () {
    test('serves /health, /v1/models, and non-streaming chat completion', () async {
      final gateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          conversationId: 'c1',
          messageId: 'm1',
          taskId: 't1',
          answerDelta: '<think>plan</think>\n',
        ),
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          conversationId: 'c1',
          messageId: 'm1',
          taskId: 't1',
          answerDelta: 'final answer',
        ),
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageEnd,
          conversationId: 'c1',
          messageId: 'm1',
        ),
      ]);

      final server = DeepSeekOpenAiProxyServer(
        gateway: gateway,
        port: 0,
        apiKey: 'secret-key',
      );
      await server.start();
      final client = HttpClient();
      try {
        final base = 'http://127.0.0.1:${server.boundPort}';

        // /health is open even with apiKey configured.
        final healthReq = await client.getUrl(Uri.parse('$base/health'));
        final healthResp = await healthReq.close();
        expect(healthResp.statusCode, HttpStatus.ok);

        // /v1/models requires Bearer token.
        final unauthReq = await client.getUrl(Uri.parse('$base/v1/models'));
        final unauthResp = await unauthReq.close();
        expect(unauthResp.statusCode, HttpStatus.unauthorized);
        await unauthResp.drain<void>();

        final modelsReq = await client.getUrl(Uri.parse('$base/v1/models'));
        modelsReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer secret-key');
        final modelsResp = await modelsReq.close();
        expect(modelsResp.statusCode, HttpStatus.ok);
        final modelsBody =
            jsonDecode(await utf8.decoder.bind(modelsResp).join()) as Map;
        expect(modelsBody['object'], 'list');
        expect((modelsBody['data'] as List), isNotEmpty);

        // Non-streaming /v1/chat/completions splits reasoning_content and content.
        final chatReq =
            await client.postUrl(Uri.parse('$base/v1/chat/completions'));
        chatReq.headers
          ..contentType = ContentType.json
          ..set(HttpHeaders.authorizationHeader, 'Bearer secret-key');
        chatReq.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': false,
          'messages': [
            {'role': 'user', 'content': 'solve it'},
          ],
        }));
        final chatResp = await chatReq.close();
        expect(chatResp.statusCode, HttpStatus.ok);
        final chatBody =
            jsonDecode(await utf8.decoder.bind(chatResp).join()) as Map;
        final choices = chatBody['choices'] as List;
        final message = (choices.first as Map)['message'] as Map;
        expect(message['role'], 'assistant');
        expect(message['reasoning_content'], 'plan');
        expect(message['content'], 'final answer');
        expect(gateway.lastQuery, 'solve it');
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('streams OpenAI SSE chunks with reasoning_content and [DONE]', () async {
      final gateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          conversationId: 'c1',
          messageId: 'm1',
          answerDelta: '<think>r',
        ),
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          conversationId: 'c1',
          messageId: 'm1',
          answerDelta: '1</think>\nA',
        ),
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          conversationId: 'c1',
          messageId: 'm1',
          answerDelta: 'B',
        ),
      ]);

      final server = DeepSeekOpenAiProxyServer(gateway: gateway, port: 0);
      await server.start();
      final client = HttpClient();
      try {
        final base = 'http://127.0.0.1:${server.boundPort}';
        final req = await client.postUrl(Uri.parse('$base/v1/chat/completions'));
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': 'go'},
          ],
        }));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok);
        final text = await utf8.decoder.bind(resp).join();
        final dataLines = text
            .split('\n')
            .where((l) => l.startsWith('data: '))
            .map((l) => l.substring(6))
            .toList();

        expect(dataLines.last, '[DONE]');
        final chunks = dataLines
            .where((d) => d != '[DONE]')
            .map((d) => jsonDecode(d) as Map)
            .toList();
        expect(
          ((chunks.first['choices'] as List).first as Map)['delta'],
          {'role': 'assistant'},
        );
        final reasoningJoined = chunks
            .map((c) => ((c['choices'] as List).first as Map)['delta'] as Map)
            .map((d) => (d['reasoning_content'] ?? '').toString())
            .join();
        final contentJoined = chunks
            .map((c) => ((c['choices'] as List).first as Map)['delta'] as Map)
            .map((d) => (d['content'] ?? '').toString())
            .join();
        expect(reasoningJoined, 'r1');
        expect(contentJoined, 'AB');
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('emulates tool_calls in non-streaming and streaming modes', () async {
      final gateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          conversationId: 'c1',
          messageId: 'm1',
          taskId: 't-tool',
          answerDelta:
              '<tool_call>{"name":"read_file","arguments":{"path":"README.md"}}</tool_call>',
        ),
      ]);

      final server = DeepSeekOpenAiProxyServer(gateway: gateway, port: 0);
      await server.start();
      final client = HttpClient();
      try {
        final base = 'http://127.0.0.1:${server.boundPort}';
        final req = await client.postUrl(Uri.parse('$base/v1/chat/completions'));
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': false,
          'tools': [
            {
              'type': 'function',
              'function': {
                'name': 'read_file',
                'description': 'Read a file',
                'parameters': {
                  'type': 'object',
                  'properties': {'path': {'type': 'string'}},
                },
              },
            },
          ],
          'messages': [
            {'role': 'user', 'content': 'read README.md'},
          ],
        }));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok);
        final body = jsonDecode(await utf8.decoder.bind(resp).join()) as Map;
        final choice = (body['choices'] as List).first as Map;
        expect(choice['finish_reason'], 'tool_calls');
        final message = choice['message'] as Map;
        final toolCalls = message['tool_calls'] as List;
        expect(toolCalls, hasLength(1));
        final fn = (toolCalls.first as Map)['function'] as Map;
        expect(fn['name'], 'read_file');
        expect(fn['arguments'], '{"path":"README.md"}');
        expect(gateway.lastQuery, contains('[Tools]'));
        expect((body['usage'] as Map)['total_tokens'], greaterThan(0));

        // Streaming tool_calls + include_usage.
        final sReq = await client.postUrl(Uri.parse('$base/v1/chat/completions'));
        sReq.headers.contentType = ContentType.json;
        sReq.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': true,
          'stream_options': {'include_usage': true},
          'tools': [
            {
              'type': 'function',
              'function': {'name': 'read_file'},
            },
          ],
          'messages': [
            {'role': 'user', 'content': 'read README.md'},
          ],
        }));
        final sResp = await sReq.close();
        final sText = await utf8.decoder.bind(sResp).join();
        final sChunks = sText
            .split('\n')
            .where((l) => l.startsWith('data: ') && !l.endsWith('[DONE]'))
            .map((l) => jsonDecode(l.substring(6)) as Map)
            .toList();
        expect(
          sChunks.any((c) {
            final choices = c['choices'] as List;
            return choices.isNotEmpty &&
                (choices.first as Map)['finish_reason'] == 'tool_calls';
          }),
          isTrue,
        );
        expect(
          sChunks.any(
            (c) =>
                c['usage'] is Map &&
                ((c['usage'] as Map)['total_tokens'] as int) > 0,
          ),
          isTrue,
        );
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('truncates on stop sequence and maps rate limit errors to 429', () async {
      final stopGateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          taskId: 'task-stop',
          answerDelta: 'part1STOPpart2',
        ),
      ]);
      final errGateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.error,
          errorMessage: 'rate limit exceeded (429)',
        ),
      ]);

      final stopServer = DeepSeekOpenAiProxyServer(gateway: stopGateway, port: 0);
      final errServer = DeepSeekOpenAiProxyServer(gateway: errGateway, port: 0);
      await stopServer.start();
      await errServer.start();
      final client = HttpClient();
      try {
        final stopReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:${stopServer.boundPort}/v1/chat/completions'),
        );
        stopReq.headers.contentType = ContentType.json;
        stopReq.write(jsonEncode({
          'model': 'hunau-llm',
          'stop': 'STOP',
          'messages': [{'role': 'user', 'content': 'go'}],
        }));
        final stopResp = await stopReq.close();
        final stopBody = jsonDecode(await utf8.decoder.bind(stopResp).join()) as Map;
        final msg = ((stopBody['choices'] as List).first as Map)['message'] as Map;
        expect(msg['content'], 'part1');
        expect(stopGateway.stoppedTaskId, 'task-stop');

        final errReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:${errServer.boundPort}/v1/chat/completions'),
        );
        errReq.headers.contentType = ContentType.json;
        errReq.write(jsonEncode({
          'model': 'hunau-llm',
          'messages': [{'role': 'user', 'content': 'go'}],
        }));
        final errResp = await errReq.close();
        expect(errResp.statusCode, HttpStatus.tooManyRequests);
        final errBody = jsonDecode(await utf8.decoder.bind(errResp).join()) as Map;
        expect((errBody['error'] as Map)['type'], 'rate_limit_error');
      } finally {
        client.close(force: true);
        await stopServer.close();
        await errServer.close();
      }
    });

    test('transparently retries once when upstream returns empty stream', () async {
      final gateway = _SequencedDeepSeekGateway([
        const [
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageDelta,
            answerDelta: '',
          ),
          DeepSeekStreamEvent(type: DeepSeekStreamEventType.messageEnd),
        ],
        const [
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageDelta,
            answerDelta: 'recovered!',
          ),
          DeepSeekStreamEvent(type: DeepSeekStreamEventType.messageEnd),
        ],
      ]);

      final server = DeepSeekOpenAiProxyServer(gateway: gateway, port: 0);
      await server.start();
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        );
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': true,
          'messages': [{'role': 'user', 'content': 'hi'}],
        }));
        final resp = await req.close();
        final text = await utf8.decoder.bind(resp).join();
        expect(resp.statusCode, HttpStatus.ok);
        expect(gateway.callCount, 2);
        expect(text, contains('recovered!'));
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('returns HTTP 502 before committing SSE when all retries are empty', () async {
      final gateway = _SequencedDeepSeekGateway([
        const [
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageDelta,
            answerDelta: '',
          ),
          DeepSeekStreamEvent(type: DeepSeekStreamEventType.messageEnd),
        ],
      ]);

      final server = DeepSeekOpenAiProxyServer(
        gateway: gateway,
        port: 0,
        maxEmptyRetries: 1,
        retryBaseDelay: Duration.zero,
      );
      await server.start();
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        );
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': true,
          'messages': [{'role': 'user', 'content': 'hi'}],
        }));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.badGateway);
        final body = jsonDecode(await utf8.decoder.bind(resp).join()) as Map;
        expect((body['error'] as Map)['code'], 'empty_upstream_response');
        expect(gateway.callCount, 2);
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('returns finish_reason length when tool_call is truncated', () async {
      final gateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          answerDelta: '<tool_call>{"name":"write","arguments":{"content":"cut',
        ),
        const DeepSeekStreamEvent(type: DeepSeekStreamEventType.messageEnd),
      ]);

      final server = DeepSeekOpenAiProxyServer(gateway: gateway, port: 0);
      await server.start();
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        );
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': true,
          'tools': [
            {
              'type': 'function',
              'function': {'name': 'write'},
            },
          ],
          'messages': [{'role': 'user', 'content': 'write file'}],
        }));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok);
        final text = await utf8.decoder.bind(resp).join();
        expect(text, contains('"finish_reason":"length"'));
        expect(text, isNot(contains('<tool_call>')));
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('supports GET /v1/models/:id, 404 model_not_found, headers, and rejects image_url', () async {
      final gateway = _FakeDeepSeekGateway([
        const DeepSeekStreamEvent(
          type: DeepSeekStreamEventType.messageDelta,
          answerDelta: 'ok',
        ),
      ]);
      final server = DeepSeekOpenAiProxyServer(gateway: gateway, port: 0);
      await server.start();
      final client = HttpClient();
      try {
        final base = 'http://127.0.0.1:${server.boundPort}';

        // Known model lookup.
        final mReq = await client.getUrl(Uri.parse('$base/v1/models/hunau-llm'));
        final mResp = await mReq.close();
        expect(mResp.statusCode, HttpStatus.ok);
        final mBody = jsonDecode(await utf8.decoder.bind(mResp).join()) as Map;
        expect(mBody['id'], 'hunau-llm');
        expect(mBody['context_length'], 30000);
        expect(mBody['max_output_tokens'], 4000);
        expect((mBody['capabilities'] as Map)['vision'], isFalse);

        // Unknown model returns 404 model_not_found.
        final nfReq = await client.getUrl(Uri.parse('$base/v1/models/gpt-99'));
        final nfResp = await nfReq.close();
        expect(nfResp.statusCode, HttpStatus.notFound);
        final nfBody = jsonDecode(await utf8.decoder.bind(nfResp).join()) as Map;
        expect((nfBody['error'] as Map)['code'], 'model_not_found');

        // image_url rejected cleanly with 400 unsupported_modality.
        final imgReq = await client.postUrl(Uri.parse('$base/v1/chat/completions'));
        imgReq.headers.contentType = ContentType.json;
        imgReq.write(jsonEncode({
          'model': 'hunau-llm',
          'messages': [
            {
              'role': 'user',
              'content': [
                {'type': 'text', 'text': 'what is this?'},
                {'type': 'image_url', 'image_url': {'url': 'data:image/png;base64,AA=='}},
              ],
            },
          ],
        }));
        final imgResp = await imgReq.close();
        expect(imgResp.statusCode, HttpStatus.badRequest);
        final imgBody = jsonDecode(await utf8.decoder.bind(imgResp).join()) as Map;
        expect((imgBody['error'] as Map)['code'], 'unsupported_modality');

        // Standard OpenAI response headers & envelope fields.
        final okReq = await client.postUrl(Uri.parse('$base/v1/chat/completions'));
        okReq.headers.contentType = ContentType.json;
        okReq.write(jsonEncode({
          'model': 'hunau-llm',
          'messages': [{'role': 'user', 'content': 'ping'}],
        }));
        final okResp = await okReq.close();
        expect(okResp.statusCode, HttpStatus.ok);
        expect(okResp.headers.value('x-request-id'), isNotEmpty);
        expect(okResp.headers.value('openai-model'), 'hunau-llm');
        expect(okResp.headers.value('openai-processing-ms'), isNotEmpty);
        final okBody = jsonDecode(await utf8.decoder.bind(okResp).join()) as Map;
        expect(okBody['system_fingerprint'], OpenAiAdapter.systemFingerprint);
        expect(
          ((okBody['choices'] as List).first as Map).containsKey('logprobs'),
          isTrue,
        );
      } finally {
        client.close(force: true);
        await server.close();
      }
    });

    test('auto-continues and stitches a truncated tool_call seamlessly', () async {
      final gateway = _SequencedDeepSeekGateway([
        const [
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageDelta,
            conversationId: 'c-cont',
            messageId: 'm-1',
            answerDelta:
                '<tool_call>{"name":"write","arguments":{"file_path":"a.py","content":"print(1)',
          ),
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageEnd,
            conversationId: 'c-cont',
            messageId: 'm-1',
          ),
        ],
        const [
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageDelta,
            conversationId: 'c-cont',
            messageId: 'm-2',
            answerDelta: 'print(1)\\nprint(2)"}}</tool_call>',
          ),
          DeepSeekStreamEvent(
            type: DeepSeekStreamEventType.messageEnd,
            conversationId: 'c-cont',
            messageId: 'm-2',
          ),
        ],
      ]);

      final server = DeepSeekOpenAiProxyServer(
        gateway: gateway,
        port: 0,
        maxContinuations: 2,
      );
      await server.start();
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        );
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'model': 'hunau-llm',
          'stream': true,
          'tools': [
            {
              'type': 'function',
              'function': {
                'name': 'write',
                'parameters': {
                  'type': 'object',
                  'required': ['file_path', 'content'],
                },
              },
            },
          ],
          'messages': [{'role': 'user', 'content': 'write a.py'}],
        }));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok);
        final text = await utf8.decoder.bind(resp).join();
        expect(gateway.callCount, 2);
        expect(text, contains('"finish_reason":"tool_calls"'));
        expect(text, contains('"name":"write"'));
        final chunks = text
            .split('\n')
            .where((l) => l.startsWith('data: ') && !l.endsWith('[DONE]'))
            .map((l) => jsonDecode(l.substring(6)) as Map)
            .toList();
        final toolChunk = chunks.firstWhere(
          (c) =>
              (((c['choices'] as List).first as Map)['delta'] as Map)
                  .containsKey('tool_calls'),
        );
        final argsStr = ((((toolChunk['choices'] as List).first as Map)['delta']
                as Map)['tool_calls'] as List)
            .first['function']['arguments'] as String;
        final args = jsonDecode(argsStr) as Map;
        expect(args['file_path'], 'a.py');
        expect(args['content'], 'print(1)\nprint(2)');
        expect(text, isNot(contains('"finish_reason":"length"')));
      } finally {
        client.close(force: true);
        await server.close();
      }
    });
  });
}
