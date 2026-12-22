import 'dart:convert';

import 'tool_models.dart';

enum _ParserState {
  text,
  think,
  toolCall,
  stopped,
}

enum ParsedEventKind {
  reasoning,
  content,
  toolCall,
  invalidToolCall,
  truncatedToolCall,
  stopped,
}

/// Typed event emitted by [UnifiedStreamParser].
class ParsedStreamEvent {
  const ParsedStreamEvent.reasoning(this.text)
      : kind = ParsedEventKind.reasoning,
        toolCall = null,
        detail = null;

  const ParsedStreamEvent.content(this.text)
      : kind = ParsedEventKind.content,
        toolCall = null,
        detail = null;

  const ParsedStreamEvent.toolCall(this.toolCall)
      : kind = ParsedEventKind.toolCall,
        text = '',
        detail = null;

  const ParsedStreamEvent.invalidToolCall({
    required this.detail,
    this.text = '',
  })  : kind = ParsedEventKind.invalidToolCall,
        toolCall = null;

  const ParsedStreamEvent.truncatedToolCall(this.detail, {this.text = ''})
      : kind = ParsedEventKind.truncatedToolCall,
        toolCall = null;

  const ParsedStreamEvent.stopped()
      : kind = ParsedEventKind.stopped,
        text = '',
        toolCall = null,
        detail = null;

  final ParsedEventKind kind;
  final String text;
  final OpenAiToolCall? toolCall;
  final String? detail;
}

/// Single-pass streaming state machine unifying:
/// - `<think>...</think>` reasoning separation
/// - `<tool_call>...</tool_call>` extraction + schema validation
/// - orphan closing tag stripping
/// - OpenAI `stop` sequence matching
/// - truncated unclosed `<tool_call>` detection (`finish_reason: "length"`)
class UnifiedStreamParser {
  UnifiedStreamParser({
    this.splitThinkTags = true,
    this.toolEmulationEnabled = true,
    List<OpenAiTool> tools = const [],
    List<String> stopSequences = const [],
    this.idPrefix = 'call',
  })  : _toolsByName = {for (final t in tools) t.name: t},
        _stopSequences =
            stopSequences.where((s) => s.isNotEmpty).toList(growable: false);

  final bool splitThinkTags;
  final bool toolEmulationEnabled;
  final Map<String, OpenAiTool> _toolsByName;
  final List<String> _stopSequences;
  final String idPrefix;

  static const String thinkOpen = '<think>';
  static const String thinkClose = '</think>';
  static const String toolOpen = '<tool_call>';
  static const String toolClose = '</tool_call>';

  _ParserState _state = _ParserState.text;
  bool _trimLeadingContent = false;
  String _pending = '';
  int _toolCounter = 0;

  bool get isStopped => _state == _ParserState.stopped;

  List<ParsedStreamEvent> push(String chunk) {
    if (_state == _ParserState.stopped || chunk.isEmpty) {
      return const [];
    }

    _pending += chunk;
    final events = <ParsedStreamEvent>[];

    while (_pending.isNotEmpty && _state != _ParserState.stopped) {
      switch (_state) {
        case _ParserState.text:
          if (!_stepText(events)) return events;
        case _ParserState.think:
          if (!_stepThink(events)) return events;
        case _ParserState.toolCall:
          if (!_stepToolCall(events)) return events;
        case _ParserState.stopped:
          return events;
      }
    }

    return events;
  }

  /// Flushes buffered data at EOF and reports truncated tool calls cleanly.
  List<ParsedStreamEvent> flush() {
    if (_state == _ParserState.stopped || _pending.isEmpty) {
      return const [];
    }

    final events = <ParsedStreamEvent>[];
    final tail = _pending;
    _pending = '';

    switch (_state) {
      case _ParserState.think:
        if (tail.isNotEmpty) {
          events.add(ParsedStreamEvent.reasoning(tail));
        }
      case _ParserState.toolCall:
        // If the model emitted a complete valid JSON tool call and simply
        // omitted the closing `</tool_call>` tag, recover it cleanly instead
        // of falsely reporting `finish_reason: "length"`.
        final recovered = _parseAndValidateToolCall(tail);
        if (recovered.kind == ParsedEventKind.toolCall) {
          events.add(recovered);
        } else {
          final preview =
              tail.length > 120 ? '${tail.substring(0, 120)}…' : tail;
          events.add(
            ParsedStreamEvent.truncatedToolCall(
              'Unclosed <tool_call> (len=${tail.length}) could not be parsed: $preview',
              text: tail,
            ),
          );
        }
      case _ParserState.text:
        final cleaned = _stripOrphanCloseTags(tail);
        if (cleaned.isNotEmpty) {
          _emitText(events, cleaned);
        }
      case _ParserState.stopped:
        break;
    }

    return events;
  }

  /// Returns `false` when more input is needed before advancing further.
  bool _stepText(List<ParsedStreamEvent> events) {
    // Find the earliest control marker in `_pending`.
    var bestIdx = -1;
    String? bestKind;

    void consider(String token, String kind) {
      final idx = _pending.indexOf(token);
      if (idx >= 0 && (bestIdx < 0 || idx < bestIdx)) {
        bestIdx = idx;
        bestKind = kind;
      }
    }

    if (splitThinkTags) {
      consider(thinkOpen, 'think_open');
      consider(thinkClose, 'orphan_think_close');
    }
    if (toolEmulationEnabled) {
      consider(toolOpen, 'tool_open');
      consider(toolClose, 'orphan_tool_close');
    }
    for (final seq in _stopSequences) {
      consider(seq, 'stop:$seq');
    }

    if (bestIdx >= 0 && bestKind != null) {
      if (bestIdx > 0) {
        _emitText(events, _pending.substring(0, bestIdx));
      }

      final kind = bestKind!;
      if (kind == 'think_open') {
        _pending = _pending.substring(bestIdx + thinkOpen.length);
        _state = _ParserState.think;
        _trimLeadingContent = false;
      } else if (kind == 'orphan_think_close') {
        _pending = _pending.substring(bestIdx + thinkClose.length);
      } else if (kind == 'tool_open') {
        _pending = _pending.substring(bestIdx + toolOpen.length);
        _state = _ParserState.toolCall;
        _trimLeadingContent = false;
      } else if (kind == 'orphan_tool_close') {
        _pending = _pending.substring(bestIdx + toolClose.length);
      } else if (kind.startsWith('stop:')) {
        _pending = '';
        _state = _ParserState.stopped;
        events.add(const ParsedStreamEvent.stopped());
      }
      return true;
    }

    // Hold back any suffix that could be the start of a watched marker.
    final watchTokens = <String>[
      if (splitThinkTags) ...[thinkOpen, thinkClose],
      if (toolEmulationEnabled) ...[toolOpen, toolClose],
      ..._stopSequences,
    ];
    final hold = _longestPartialPrefixSuffix(_pending, watchTokens);
    if (hold > 0) {
      final safe = _pending.substring(0, _pending.length - hold);
      if (safe.isNotEmpty) {
        _emitText(events, safe);
      }
      _pending = _pending.substring(_pending.length - hold);
      return false;
    }

    _emitText(events, _pending);
    _pending = '';
    return true;
  }

  bool _stepThink(List<ParsedStreamEvent> events) {
    final closeIdx = _pending.indexOf(thinkClose);
    if (closeIdx >= 0) {
      if (closeIdx > 0) {
        events.add(
          ParsedStreamEvent.reasoning(_pending.substring(0, closeIdx)),
        );
      }
      _pending = _pending.substring(closeIdx + thinkClose.length);
      _state = _ParserState.text;
      _trimLeadingContent = true;
      return true;
    }

    final hold = _longestPartialPrefixSuffix(_pending, const [thinkClose]);
    if (hold > 0) {
      final safe = _pending.substring(0, _pending.length - hold);
      if (safe.isNotEmpty) {
        events.add(ParsedStreamEvent.reasoning(safe));
      }
      _pending = _pending.substring(_pending.length - hold);
      return false;
    }

    events.add(ParsedStreamEvent.reasoning(_pending));
    _pending = '';
    return true;
  }

  bool _stepToolCall(List<ParsedStreamEvent> events) {
    final closeIdx = _pending.indexOf(toolClose);
    if (closeIdx < 0) {
      return false;
    }

    final rawPayload = _pending.substring(0, closeIdx);
    _pending = _pending.substring(closeIdx + toolClose.length);
    _state = _ParserState.text;
    _trimLeadingContent = true;

    final outcome = _parseAndValidateToolCall(rawPayload);
    events.add(outcome);
    return true;
  }

  ParsedStreamEvent _parseAndValidateToolCall(String rawPayload) {
    final cleaned = stripMarkdownCodeFence(rawPayload).trim();
    if (cleaned.isEmpty) {
      return const ParsedStreamEvent.invalidToolCall(
        detail: 'Empty <tool_call> block.',
      );
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(cleaned);
    } catch (e) {
      return ParsedStreamEvent.invalidToolCall(
        detail: 'Malformed JSON in <tool_call>: $e',
        text: '$toolOpen$rawPayload$toolClose',
      );
    }

    if (decoded is! Map) {
      return ParsedStreamEvent.invalidToolCall(
        detail: '<tool_call> JSON must be an object.',
        text: '$toolOpen$rawPayload$toolClose',
      );
    }

    final fn = decoded['function'];
    final source = fn is Map ? fn : decoded;
    final name = (source['name'] ?? '').toString().trim();
    if (name.isEmpty) {
      return ParsedStreamEvent.invalidToolCall(
        detail: '<tool_call> is missing tool `name`.',
        text: '$toolOpen$rawPayload$toolClose',
      );
    }

    final toolDef = _toolsByName[name];
    if (_toolsByName.isNotEmpty && toolDef == null) {
      return ParsedStreamEvent.invalidToolCall(
        detail: 'Tool "$name" is not in the declared tool list.',
        text: '$toolOpen$rawPayload$toolClose',
      );
    }

    final argsRaw = source['arguments'];
    Map<String, dynamic>? argsMap;
    String argsJson;
    if (argsRaw is String) {
      final trimmed = argsRaw.trim();
      argsJson = trimmed.isEmpty ? '{}' : trimmed;
      try {
        final reparsed = jsonDecode(argsJson);
        if (reparsed is Map) argsMap = Map<String, dynamic>.from(reparsed);
      } catch (_) {
        return ParsedStreamEvent.invalidToolCall(
          detail: 'Tool "$name" arguments string is not valid JSON.',
          text: '$toolOpen$rawPayload$toolClose',
        );
      }
    } else if (argsRaw is Map) {
      argsMap = Map<String, dynamic>.from(argsRaw);
      argsJson = jsonEncode(argsMap);
    } else if (argsRaw == null) {
      argsMap = const {};
      argsJson = '{}';
    } else {
      return ParsedStreamEvent.invalidToolCall(
        detail: 'Tool "$name" arguments must be a JSON object.',
        text: '$toolOpen$rawPayload$toolClose',
      );
    }

    if (toolDef != null) {
      final missing = toolDef.requiredParameters
          .where((req) => argsMap == null || !argsMap.containsKey(req))
          .toList(growable: false);
      if (missing.isNotEmpty) {
        return ParsedStreamEvent.invalidToolCall(
          detail:
              'Tool "$name" missing required parameter(s): ${missing.join(', ')}',
        );
      }
    }

    _toolCounter++;
    final ts = DateTime.now().millisecondsSinceEpoch;
    return ParsedStreamEvent.toolCall(
      OpenAiToolCall(
        id: '${idPrefix}_${ts}_$_toolCounter',
        name: name,
        argumentsJson: argsJson,
      ),
    );
  }

  void _emitText(List<ParsedStreamEvent> events, String raw) {
    var text = raw;
    if (_trimLeadingContent) {
      text = text.trimLeft();
      if (text.isEmpty) return;
      _trimLeadingContent = false;
    }
    if (text.isNotEmpty) {
      events.add(ParsedStreamEvent.content(text));
    }
  }

  String _stripOrphanCloseTags(String text) {
    var out = text;
    if (splitThinkTags && out.contains(thinkClose)) {
      out = out.replaceAll(thinkClose, '');
    }
    if (toolEmulationEnabled && out.contains(toolClose)) {
      out = out.replaceAll(toolClose, '');
    }
    return out;
  }

  /// Stitches a continuation chunk onto an existing unclosed `<tool_call>`
  /// tail, deduplicating any overlapping anchor prefix repeated by the model.
  static String stitchContinuation(String existingTail, String continuation) {
    var next = stripMarkdownCodeFence(continuation);
    if (next.isEmpty) return existingTail;
    // Drop accidental repeated opening tag at the start of a continuation.
    if (next.startsWith(toolOpen)) {
      next = next.substring(toolOpen.length);
    }
    final maxOverlap = existingTail.length < 160 ? existingTail.length : 160;
    final limit = maxOverlap < next.length ? maxOverlap : next.length;
    var overlap = 0;
    for (var len = limit; len >= 4; len--) {
      if (existingTail.endsWith(next.substring(0, len))) {
        overlap = len;
        break;
      }
    }
    return existingTail + next.substring(overlap);
  }

  static int _longestPartialPrefixSuffix(String text, List<String> tokens) {
    var best = 0;
    for (final token in tokens) {
      final maxLen =
          text.length < token.length - 1 ? text.length : token.length - 1;
      for (var len = maxLen; len > best; len--) {
        if (text.endsWith(token.substring(0, len))) {
          best = len;
          break;
        }
      }
    }
    return best;
  }
}
