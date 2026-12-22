import 'dart:convert';

/// Normalized OpenAI tool definition (`type: "function"`).
class OpenAiTool {
  const OpenAiTool({
    required this.name,
    this.description = '',
    this.parameters,
  });

  final String name;
  final String description;
  final Map<String, dynamic>? parameters;

  List<String> get requiredParameters {
    final req = parameters?['required'];
    if (req is! List) return const [];
    return req.map((e) => e.toString()).toList(growable: false);
  }

  static OpenAiTool? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final fn = raw['function'];
    final source = fn is Map ? fn : raw;
    final name = (source['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final description = (source['description'] ?? '').toString().trim();
    final paramsRaw = source['parameters'];
    return OpenAiTool(
      name: name,
      description: description,
      parameters:
          paramsRaw is Map ? Map<String, dynamic>.from(paramsRaw) : null,
    );
  }

  Map<String, dynamic> toPromptJson() => {
        'name': name,
        if (description.isNotEmpty) 'description': description,
        if (parameters != null) 'parameters': parameters,
      };
}

/// Normalized OpenAI tool call emitted by the assistant.
class OpenAiToolCall {
  const OpenAiToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
  });

  final String id;
  final String name;
  final String argumentsJson;

  Map<String, dynamic> toOpenAiJson() => {
        'id': id,
        'type': 'function',
        'function': {
          'name': name,
          'arguments': argumentsJson,
        },
      };

  Map<String, dynamic> toStreamDeltaJson(int index) => {
        'index': index,
        'id': id,
        'type': 'function',
        'function': {
          'name': name,
          'arguments': argumentsJson,
        },
      };

  static OpenAiToolCall? fromOpenAiJson(dynamic raw) {
    if (raw is! Map) return null;
    final fn = raw['function'];
    if (fn is! Map) return null;
    final name = (fn['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final id = (raw['id'] ?? '').toString().trim();
    final argsRaw = fn['arguments'];
    final argsJson = argsRaw is String
        ? argsRaw
        : jsonEncode(argsRaw ?? const <String, dynamic>{});
    return OpenAiToolCall(
      id: id.isEmpty ? 'call_unknown' : id,
      name: name,
      argumentsJson: argsJson,
    );
  }
}

/// Thrown when a client sends a modality (e.g. `image_url`) unsupported by
/// this text-only backend.
class UnsupportedModalityException implements Exception {
  const UnsupportedModalityException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Minimal normalized OpenAI chat message.
class OpenAiMessage {
  const OpenAiMessage({
    required this.role,
    required this.content,
    this.toolCallId,
    this.toolCalls = const [],
  });

  final String role;
  final String content;
  final String? toolCallId;
  final List<OpenAiToolCall> toolCalls;

  OpenAiMessage copyWith({String? content}) => OpenAiMessage(
        role: role,
        content: content ?? this.content,
        toolCallId: toolCallId,
        toolCalls: toolCalls,
      );

  static OpenAiMessage? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final role = (raw['role'] ?? 'user').toString().trim().toLowerCase();
    final content = extractContent(raw['content']);
    final toolCallId = raw['tool_call_id']?.toString();
    final toolCalls = <OpenAiToolCall>[];
    final rawCalls = raw['tool_calls'];
    if (rawCalls is List) {
      for (final item in rawCalls) {
        final tc = OpenAiToolCall.fromOpenAiJson(item);
        if (tc != null) toolCalls.add(tc);
      }
    }
    return OpenAiMessage(
      role: role.isEmpty ? 'user' : role,
      content: content,
      toolCallId: toolCallId,
      toolCalls: toolCalls,
    );
  }

  /// Extracts plain text from either a string or OpenAI content-part list.
  static String extractContent(dynamic raw) {
    if (raw == null) return '';
    if (raw is String) return raw;
    if (raw is List) {
      final parts = <String>[];
      for (final item in raw) {
        if (item is String) {
          parts.add(item);
        } else if (item is Map) {
          final type = (item['type'] ?? '').toString().toLowerCase();
          if (type == 'image_url' || type == 'input_audio' || type == 'file') {
            throw UnsupportedModalityException(
              'Unsupported content modality "$type": this model is text-only.',
            );
          }
          if (type == 'text' || type.isEmpty) {
            final text = item['text']?.toString();
            if (text != null && text.isNotEmpty) {
              parts.add(text);
            }
          }
        }
      }
      return parts.join('\n');
    }
    return raw.toString();
  }
}

/// Parsed OpenAI `/v1/chat/completions` request fields used by this proxy.
class OpenAiChatRequest {
  const OpenAiChatRequest({
    required this.model,
    required this.messages,
    required this.stream,
    this.includeUsage = false,
    this.tools = const [],
    this.toolChoice,
    this.stop = const [],
    this.responseFormat,
  });

  static const String defaultModelId = 'hunau-llm';

  final String model;
  final List<OpenAiMessage> messages;
  final bool stream;
  final bool includeUsage;
  final List<OpenAiTool> tools;
  final dynamic toolChoice;
  final List<String> stop;
  final Map<String, dynamic>? responseFormat;

  bool get hasActiveTools =>
      tools.isNotEmpty &&
      !(toolChoice is String &&
          (toolChoice as String).toLowerCase() == 'none');

  bool get wantsJsonOutput {
    final type = (responseFormat?['type'] ?? '').toString().toLowerCase();
    return type == 'json_object' || type == 'json_schema';
  }

  factory OpenAiChatRequest.fromJson(
    Map<String, dynamic> json, {
    String defaultModel = defaultModelId,
  }) {
    final modelRaw = (json['model'] ?? '').toString().trim();
    final rawMessages = json['messages'];
    if (rawMessages is! List || rawMessages.isEmpty) {
      throw const FormatException(
        '`messages` must be a non-empty array of message objects.',
      );
    }
    final messages = <OpenAiMessage>[];
    for (final item in rawMessages) {
      final msg = OpenAiMessage.fromJson(item);
      if (msg != null) messages.add(msg);
    }
    if (messages.isEmpty) {
      throw const FormatException('`messages` contains no valid entries.');
    }

    final stream = json['stream'] == true;
    final streamOptions = json['stream_options'];
    final includeUsage =
        streamOptions is Map && streamOptions['include_usage'] == true;

    final tools = <OpenAiTool>[];
    final rawTools = json['tools'];
    if (rawTools is List) {
      for (final item in rawTools) {
        final tool = OpenAiTool.fromJson(item);
        if (tool != null) tools.add(tool);
      }
    }

    final stop = <String>[];
    final rawStop = json['stop'];
    if (rawStop is String && rawStop.isNotEmpty) {
      stop.add(rawStop);
    } else if (rawStop is List) {
      for (final item in rawStop) {
        if (item is String && item.isNotEmpty) {
          stop.add(item);
        }
      }
    }

    final rawFormat = json['response_format'];
    final responseFormat =
        rawFormat is Map ? Map<String, dynamic>.from(rawFormat) : null;

    return OpenAiChatRequest(
      model: modelRaw.isEmpty ? defaultModel : modelRaw,
      messages: messages,
      stream: stream,
      includeUsage: includeUsage,
      tools: tools,
      toolChoice: json['tool_choice'],
      stop: stop,
      responseFormat: responseFormat,
    );
  }
}

/// Strips a surrounding markdown code fence (e.g. ```` ```json ... ``` ````).
String stripMarkdownCodeFence(String text) {
  final trimmed = text.trim();
  if (!trimmed.startsWith('```')) return trimmed;
  final firstNewline = trimmed.indexOf('\n');
  if (firstNewline < 0) return trimmed;
  final endFence = trimmed.lastIndexOf('```');
  if (endFence <= firstNewline) return trimmed;
  return trimmed.substring(firstNewline + 1, endFence).trim();
}

/// Builds compact prompt instructions that emulate OpenAI `tools` and
/// `response_format` on top of a plain-text Dify WebApp endpoint.
class ToolPromptBuilder {
  const ToolPromptBuilder._();

  static String? buildToolsInstruction({
    required List<OpenAiTool> tools,
    required dynamic toolChoice,
    bool compact = true,
  }) {
    if (tools.isEmpty) return null;
    if (toolChoice is String && toolChoice.toLowerCase() == 'none') {
      return null;
    }

    final buffer = StringBuffer()
      ..writeln('[Tools]')
      ..writeln(
        'When you need to call a tool, output ONLY one or more XML blocks in this exact format:',
      )
      ..writeln('<tool_call>{"name":"TOOL_NAME","arguments":{}}</tool_call>')
      ..writeln(
        'Wait for the tool result in the next message before continuing. '
        'Required parameters are marked with *. Keep file writes concise and split large files into smaller steps. '
        'If no tool is needed, reply normally.',
      );

    if (toolChoice is String && toolChoice.toLowerCase() == 'required') {
      buffer.writeln(
        'IMPORTANT: You MUST call at least one tool in this response.',
      );
    } else if (toolChoice is Map) {
      final fn = toolChoice['function'];
      final name = (fn is Map ? fn['name'] : toolChoice['name'])?.toString();
      if (name != null && name.trim().isNotEmpty) {
        buffer.writeln(
          'IMPORTANT: You MUST call the tool "${name.trim()}" in this response.',
        );
      }
    }

    if (compact) {
      buffer.writeln('Available tools:');
      for (final tool in tools) {
        buffer.writeln('- ${_formatCompactTool(tool)}');
      }
    } else {
      final specs = tools.map((t) => t.toPromptJson()).toList(growable: false);
      buffer.writeln('Available tools (JSON):');
      buffer.write(jsonEncode(specs));
    }
    return buffer.toString().trimRight();
  }

  static String? buildResponseFormatInstruction(
    Map<String, dynamic>? responseFormat,
  ) {
    if (responseFormat == null) return null;
    final type = (responseFormat['type'] ?? '').toString().toLowerCase();
    if (type == 'json_object') {
      return '[Output Format]\n'
          'Respond with a single valid JSON object only. '
          'Do not include markdown code fences or commentary outside the JSON.';
    }
    if (type == 'json_schema') {
      final schemaObj = responseFormat['json_schema'];
      final schema = schemaObj is Map ? schemaObj['schema'] : null;
      final buffer = StringBuffer()
        ..writeln('[Output Format]')
        ..writeln(
          'Respond with a single valid JSON value conforming to this schema only. '
          'Do not include markdown code fences or commentary outside the JSON.',
        );
      if (schema != null) {
        buffer.write(jsonEncode(schema));
      }
      return buffer.toString();
    }
    return null;
  }

  static String _formatCompactTool(OpenAiTool tool) {
    final params = tool.parameters;
    final argParts = <String>[];
    if (params != null) {
      final props = params['properties'];
      final requiredRaw = params['required'];
      final requiredSet = requiredRaw is List
          ? requiredRaw.map((e) => e.toString()).toSet()
          : const <String>{};
      if (props is Map) {
        for (final entry in props.entries) {
          final key = entry.key.toString();
          final spec = entry.value;
          final typeLabel = _compactType(spec);
          final suffix = requiredSet.contains(key) ? '*' : '?';
          argParts.add('$key$suffix: $typeLabel');
        }
      }
    }

    final desc = _shortenDescription(tool.description, maxChars: 100);
    final sig = '${tool.name}(${argParts.join(', ')})';
    return desc.isEmpty ? sig : '$sig — $desc';
  }

  static String _compactType(dynamic spec) {
    if (spec is! Map) return 'any';
    final enumVals = spec['enum'];
    if (enumVals is List && enumVals.isNotEmpty) {
      final preview = enumVals.take(6).map((e) => e.toString()).join('|');
      return enumVals.length > 6 ? 'enum($preview|...)' : 'enum($preview)';
    }
    final type = spec['type'];
    if (type is List) {
      return type.map((e) => e.toString()).join('|');
    }
    final t = (type ?? 'any').toString();
    if (t == 'array' && spec['items'] is Map) {
      return 'array<${_compactType(spec['items'])}>';
    }
    return t;
  }

  static String _shortenDescription(String raw, {required int maxChars}) {
    final singleLine = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (singleLine.isEmpty) return '';
    if (singleLine.length <= maxChars) return singleLine;
    return '${singleLine.substring(0, maxChars - 1)}…';
  }
}
