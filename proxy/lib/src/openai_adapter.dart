import 'dart:collection';
import 'dart:convert';

import 'budget_manager.dart';
import 'token_estimator.dart';
import 'tool_models.dart';

/// How OpenAI stateless `messages[]` are mapped onto Dify's stateful API.
enum ConversationMode {
  /// Always serialize the full message list into a single Dify `query`.
  stateless,

  /// Cache `(conversationId, parentMessageId)` keyed by message history prefix
  /// and send only the latest user turn on matches; falls back to stateless on
  /// cache miss or history rewrite.
  reuse,
}

/// Mapped HTTP error semantics for upstream Dify errors.
class MappedUpstreamError {
  const MappedUpstreamError({
    required this.statusCode,
    required this.type,
    required this.code,
    required this.message,
  });

  final int statusCode;
  final String type;
  final String code;
  final String message;
}

/// Prepared Dify call resolved from an [OpenAiChatRequest].
class PreparedDifyCall {
  const PreparedDifyCall({
    required this.query,
    required this.conversationId,
    required this.parentMessageId,
    required this.reusedConversation,
    required this.baseMessages,
    required this.lastUserContent,
    required this.toolsSignature,
    required this.fullPromptText,
    required this.breakdown,
  });

  final String query;
  final String conversationId;
  final String? parentMessageId;
  final bool reusedConversation;
  final List<OpenAiMessage> baseMessages;
  final String lastUserContent;
  final String toolsSignature;

  /// Full logical OpenAI prompt text (protocol + all messages), used to report
  /// accurate `usage.prompt_tokens` even when `reuse` mode sends only a delta.
  final String fullPromptText;
  final BudgetBreakdown breakdown;
}

class _CachedConversation {
  const _CachedConversation({
    required this.conversationId,
    required this.parentMessageId,
    required this.toolsSignature,
  });

  final String conversationId;
  final String? parentMessageId;
  final String toolsSignature;
}

/// Adapts OpenAI Chat Completions requests/responses to HUNAU's Dify-backed
/// `DeepSeekGateway` with hard context budgeting and protocol emulation.
class OpenAiAdapter {
  OpenAiAdapter({
    this.conversationMode = ConversationMode.reuse,
    this.maxCachedConversations = 64,
    this.toolEmulationEnabled = true,
    ContextBudgetConfig budgetConfig = const ContextBudgetConfig(),
  }) : budgetManager = ContextBudgetManager(budgetConfig);

  static const String defaultModelId = OpenAiChatRequest.defaultModelId;
  static const List<String> advertisedModels = <String>[
    defaultModelId,
  ];

  final ConversationMode conversationMode;
  final int maxCachedConversations;
  final bool toolEmulationEnabled;
  final ContextBudgetManager budgetManager;

  final LinkedHashMap<String, _CachedConversation> _cache =
      LinkedHashMap<String, _CachedConversation>();

  /// Number of cached conversation prefixes currently retained in memory.
  int get cachedConversationCount => _cache.length;

  /// Clears all cached `conversation_id` prefix entries.
  void clearConversationCache() => _cache.clear();

  static const String systemFingerprint = 'fp_hunau_dify_32k';

  Map<String, dynamic> buildModelObject(String id, {int? created}) {
    return {
      'id': id,
      'object': 'model',
      'created': created ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000),
      'owned_by': 'hunau',
      // Advisory capability metadata aligned with measured backend limits.
      'context_length': 30000,
      'max_output_tokens': 4000,
      'modalities': {
        'input': ['text'],
        'output': ['text'],
      },
      'capabilities': {
        'vision': false,
        'tools': toolEmulationEnabled,
      },
    };
  }

  Map<String, dynamic>? findModelById(String id) {
    if (!advertisedModels.contains(id)) return null;
    return buildModelObject(id);
  }

  Map<String, dynamic> buildModelsResponse() {
    final created = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return {
      'object': 'list',
      'data': advertisedModels
          .map((id) => buildModelObject(id, created: created))
          .toList(growable: false),
    };
  }

  PreparedDifyCall prepareCall(
    OpenAiChatRequest request, {
    String? explicitConversationId,
  }) {
    final messages = request.messages;
    final last = messages.last;
    final injections = _buildInjections(request);
    final toolsSig = injections;

    final fullBody = formatMessages(messages);
    final fullPromptText =
        injections.isEmpty ? fullBody : '$injections\n\n$fullBody';

    if (explicitConversationId != null && explicitConversationId.isNotEmpty) {
      final deltaMsgs = last.role == 'user' ? [last] : messages;
      final query = formatMessages(deltaMsgs);
      return PreparedDifyCall(
        query: query,
        conversationId: explicitConversationId,
        parentMessageId: null,
        reusedConversation: true,
        baseMessages: messages,
        lastUserContent: last.content,
        toolsSignature: toolsSig,
        fullPromptText: fullPromptText,
        breakdown: BudgetBreakdown(
          protocolChars: 0,
          systemChars: 0,
          historyChars: query.length,
          totalChars: query.length,
          truncatedMessages: 0,
          droppedMessages: 0,
        ),
      );
    }

    // Longest matching prefix reuse: works for BOTH plain chat turns AND
    // multi-step tool-calling loops (sends only the new user/tool delta!).
    if (conversationMode == ConversationMode.reuse && messages.length >= 2) {
      for (var prefixLen = messages.length - 1; prefixLen >= 1; prefixLen--) {
        final prefixKey = _historyKey(messages.sublist(0, prefixLen));
        final hit = _cache[prefixKey];
        if (hit != null && hit.toolsSignature == toolsSig) {
          // Move to most-recently-used.
          _cache.remove(prefixKey);
          _cache[prefixKey] = hit;
          final deltaMessages = messages.sublist(prefixLen);
          final budgeted = budgetManager.fit(
            messages: deltaMessages,
            protocolBlock: '',
            measureSerialized: (msgs) => formatMessages(msgs).length,
          );
          final deltaQuery = formatMessages(budgeted.messages);
          return PreparedDifyCall(
            query: deltaQuery,
            conversationId: hit.conversationId,
            parentMessageId: hit.parentMessageId,
            reusedConversation: true,
            baseMessages: messages,
            lastUserContent: last.content,
            toolsSignature: toolsSig,
            fullPromptText: fullPromptText,
            breakdown: budgeted.breakdown,
          );
        }
      }
    }

    final budgeted = budgetManager.fit(
      messages: messages,
      protocolBlock: injections,
      measureSerialized: (msgs) => formatMessages(msgs).length,
    );
    final body = formatMessages(budgeted.messages);
    final query = budgeted.protocolBlock.isEmpty
        ? body
        : '${budgeted.protocolBlock}\n\n$body';

    return PreparedDifyCall(
      query: query,
      conversationId: '',
      parentMessageId: null,
      reusedConversation: false,
      baseMessages: messages,
      lastUserContent: last.content,
      toolsSignature: toolsSig,
      fullPromptText: fullPromptText,
      breakdown: budgeted.breakdown,
    );
  }

  String _buildInjections(OpenAiChatRequest request) {
    final sections = <String>[];
    if (toolEmulationEnabled && request.hasActiveTools) {
      final toolPrompt = ToolPromptBuilder.buildToolsInstruction(
        tools: request.tools,
        toolChoice: request.toolChoice,
      );
      if (toolPrompt != null) sections.add(toolPrompt);
    }
    final formatPrompt =
        ToolPromptBuilder.buildResponseFormatInstruction(request.responseFormat);
    if (formatPrompt != null) sections.add(formatPrompt);
    return sections.join('\n\n');
  }

  void recordCompletion({
    required PreparedDifyCall call,
    required String conversationId,
    required String? messageId,
    required String assistantContent,
    List<OpenAiToolCall> toolCalls = const [],
  }) {
    if (conversationMode != ConversationMode.reuse) return;
    if (conversationId.isEmpty) return;

    final nextHistory = <OpenAiMessage>[
      ...call.baseMessages,
      OpenAiMessage(
        role: 'assistant',
        content: assistantContent,
        toolCalls: toolCalls,
      ),
    ];
    final key = _historyKey(nextHistory);
    _cache.remove(key);
    _cache[key] = _CachedConversation(
      conversationId: conversationId,
      parentMessageId: messageId,
      toolsSignature: call.toolsSignature,
    );
    while (_cache.length > maxCachedConversations) {
      _cache.remove(_cache.keys.first);
    }
  }

  static String formatMessages(List<OpenAiMessage> messages) {
    if (messages.length == 1 &&
        messages.first.role == 'user' &&
        messages.first.toolCalls.isEmpty) {
      return messages.first.content;
    }
    final buffer = StringBuffer();
    for (var i = 0; i < messages.length; i++) {
      final msg = messages[i];
      if (i > 0) buffer.write('\n\n');
      final tag = switch (msg.role) {
        'system' => '[System]',
        'assistant' => '[Assistant]',
        'tool' => msg.toolCallId != null
            ? '[Tool Result:${msg.toolCallId}]'
            : '[Tool Result]',
        _ => '[User]',
      };
      buffer.write('$tag\n');
      if (msg.content.isNotEmpty) {
        buffer.write(msg.content);
      }
      if (msg.toolCalls.isNotEmpty) {
        if (msg.content.isNotEmpty) buffer.write('\n');
        for (var j = 0; j < msg.toolCalls.length; j++) {
          if (j > 0) buffer.write('\n');
          final tc = msg.toolCalls[j];
          buffer.write(
            '<tool_call>'
            '${jsonEncode({'name': tc.name, 'arguments': _decodeArgsOrString(tc.argumentsJson)})}'
            '</tool_call>',
          );
        }
      }
    }
    return buffer.toString();
  }

  static dynamic _decodeArgsOrString(String argsJson) {
    try {
      return jsonDecode(argsJson);
    } catch (_) {
      return argsJson;
    }
  }

  static String _historyKey(List<OpenAiMessage> messages) {
    final normalized = messages
        .map(
          (m) => {
            'r': m.role,
            'c': m.content,
            't': m.toolCallId ?? '',
            // Match on tool name + arguments (OpenAI IDs may differ or be regenerated by client).
            'tc': m.toolCalls
                .map((c) => {'n': c.name, 'a': c.argumentsJson})
                .toList(),
          },
        )
        .toList(growable: false);
    return jsonEncode(normalized);
  }

  static MappedUpstreamError mapUpstreamError(String rawMessage) {
    final lower = rawMessage.toLowerCase();
    if (lower.contains('rate limit') ||
        lower.contains('too many requests') ||
        lower.contains('429') ||
        rawMessage.contains('限流') ||
        rawMessage.contains('频率')) {
      return MappedUpstreamError(
        statusCode: 429,
        type: 'rate_limit_error',
        code: 'rate_limit_exceeded',
        message: rawMessage,
      );
    }
    if (lower.contains('unauthorized') ||
        lower.contains('invalid token') ||
        lower.contains('token expired') ||
        lower.contains('401')) {
      return MappedUpstreamError(
        statusCode: 401,
        type: 'authentication_error',
        code: 'invalid_api_key',
        message: rawMessage,
      );
    }
    if (lower.contains('timeout') ||
        lower.contains('timed out') ||
        lower.contains('504') ||
        rawMessage.contains('超时')) {
      return MappedUpstreamError(
        statusCode: 504,
        type: 'timeout_error',
        code: 'upstream_timeout',
        message: rawMessage,
      );
    }
    if (lower.contains('context length') ||
        lower.contains('too long') ||
        lower.contains('maximum context') ||
        rawMessage.contains('超出') ||
        rawMessage.contains('过长')) {
      return MappedUpstreamError(
        statusCode: 400,
        type: 'invalid_request_error',
        code: 'context_length_exceeded',
        message: rawMessage,
      );
    }
    return MappedUpstreamError(
      statusCode: 502,
      type: 'upstream_error',
      code: 'upstream_error',
      message: rawMessage,
    );
  }

  static Map<String, dynamic> buildCompletionResponse({
    required String id,
    required int created,
    required String model,
    required String content,
    required String promptText,
    String reasoningContent = '',
    List<OpenAiToolCall> toolCalls = const [],
    String? finishReason,
  }) {
    final resolvedFinish =
        finishReason ?? (toolCalls.isNotEmpty ? 'tool_calls' : 'stop');
    final message = <String, dynamic>{
      'role': 'assistant',
      'content': content.isEmpty && toolCalls.isNotEmpty ? null : content,
      if (reasoningContent.isNotEmpty) 'reasoning_content': reasoningContent,
      if (toolCalls.isNotEmpty)
        'tool_calls': toolCalls.map((t) => t.toOpenAiJson()).toList(),
    };
    final completionText = StringBuffer()
      ..write(reasoningContent)
      ..write(content);
    for (final tc in toolCalls) {
      completionText.write(tc.name);
      completionText.write(tc.argumentsJson);
    }
    return {
      'id': id,
      'object': 'chat.completion',
      'created': created,
      'model': model,
      'system_fingerprint': systemFingerprint,
      'choices': [
        {
          'index': 0,
          'message': message,
          'logprobs': null,
          'finish_reason': resolvedFinish,
        },
      ],
      'usage': TokenEstimator.estimateUsage(
        prompt: promptText,
        completion: completionText.toString(),
      ),
    };
  }

  static Map<String, dynamic> buildChunkResponse({
    required String id,
    required int created,
    required String model,
    Map<String, dynamic> delta = const {},
    String? finishReason,
    Map<String, int>? usage,
  }) {
    return {
      'id': id,
      'object': 'chat.completion.chunk',
      'created': created,
      'model': model,
      'system_fingerprint': systemFingerprint,
      'choices': usage != null
          ? const <Map<String, dynamic>>[]
          : [
              {
                'index': 0,
                'delta': delta,
                'logprobs': null,
                'finish_reason': finishReason,
              },
            ],
      if (usage != null) 'usage': usage,
    };
  }

  static Map<String, dynamic> buildErrorResponse(
    String message, {
    String type = 'server_error',
    String? code,
  }) {
    return {
      'error': {
        'message': message,
        'type': type,
        if (code != null) 'code': code,
      },
    };
  }
}
