import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:test/test.dart';

void main() {
  group('UnifiedStreamParser', () {
    test('splits think, content, orphan close tags, and tool calls across chunks', () {
      final parser = UnifiedStreamParser(
        tools: const [
          OpenAiTool(
            name: 'read_file',
            parameters: {
              'type': 'object',
              'required': ['path'],
              'properties': {
                'path': {'type': 'string'},
              },
            },
          ),
        ],
      );

      final events = <ParsedStreamEvent>[];
      for (final chunk in [
        '<th',
        'ink>plan</thi',
        'nk>\n\nChecking',
        ' </tool_',
        'call><tool_call>{"name":"read_file","arguments":{"path":"a.dart"}}</tool',
        '_call> ok',
      ]) {
        events.addAll(parser.push(chunk));
      }
      events.addAll(parser.flush());

      final reasoning = events
          .where((e) => e.kind == ParsedEventKind.reasoning)
          .map((e) => e.text)
          .join();
      final content = events
          .where((e) => e.kind == ParsedEventKind.content)
          .map((e) => e.text)
          .join();
      final toolCalls = events
          .where((e) => e.kind == ParsedEventKind.toolCall)
          .map((e) => e.toolCall!)
          .toList();

      expect(reasoning, 'plan');
      expect(content, 'Checking ok');
      expect(toolCalls, hasLength(1));
      expect(toolCalls.first.name, 'read_file');
      expect(toolCalls.first.argumentsJson, '{"path":"a.dart"}');
    });

    test('reports missing required parameters as invalidToolCall', () {
      final parser = UnifiedStreamParser(
        tools: const [
          OpenAiTool(
            name: 'write',
            parameters: {
              'type': 'object',
              'required': ['file_path', 'content'],
            },
          ),
        ],
      );

      final events = parser.push(
        '<tool_call>{"name":"write","arguments":{"file_path":"a.py"}}</tool_call>',
      );
      expect(events, hasLength(1));
      expect(events.first.kind, ParsedEventKind.invalidToolCall);
      expect(events.first.detail, contains('content'));
    });

    test('recovers complete valid tool_call when closing tag is omitted at EOF', () {
      final parser = UnifiedStreamParser(
        tools: const [
          OpenAiTool(
            name: 'read_file',
            parameters: {
              'type': 'object',
              'required': ['path'],
            },
          ),
        ],
      );
      final ev1 =
          parser.push('<tool_call>{"name":"read_file","arguments":{"path":"a.dxf"}}');
      final ev2 = parser.flush();

      expect(ev1, isEmpty);
      expect(ev2, hasLength(1));
      expect(ev2.first.kind, ParsedEventKind.toolCall);
      expect(ev2.first.toolCall!.name, 'read_file');
      expect(ev2.first.toolCall!.argumentsJson, '{"path":"a.dxf"}');
    });

    test('reports unclosed truncated tool_call on flush instead of leaking XML', () {
      final parser = UnifiedStreamParser(
        tools: const [OpenAiTool(name: 'write')],
      );
      final ev1 = parser.push('<tool_call>{"name":"write","arguments":{"c":"abc');
      final ev2 = parser.flush();

      expect(ev1, isEmpty);
      expect(ev2, hasLength(1));
      expect(ev2.first.kind, ParsedEventKind.truncatedToolCall);
    });

    test('stops immediately when stop sequence spans chunks', () {
      final parser = UnifiedStreamParser(stopSequences: const ['<END>']);
      final all = <ParsedStreamEvent>[];
      all.addAll(parser.push('hello <E'));
      all.addAll(parser.push('ND>ignored'));
      all.addAll(parser.push('more'));

      expect(parser.isStopped, isTrue);
      final content = all
          .where((e) => e.kind == ParsedEventKind.content)
          .map((e) => e.text)
          .join();
      expect(content, 'hello ');
    });
  });

  group('ToolPromptBuilder', () {
    test('renders compact tool signatures to stay under Dify query limits', () {
      final prompt = ToolPromptBuilder.buildToolsInstruction(
        tools: const [
          OpenAiTool(
            name: 'read_file',
            description: 'Read a file from disk.\nSupports offset and limit.',
            parameters: {
              'type': 'object',
              'required': ['path'],
              'properties': {
                'path': {'type': 'string', 'description': 'very long description'},
                'offset': {'type': 'integer'},
                'mode': {'enum': ['text', 'binary']},
              },
            },
          ),
        ],
        toolChoice: 'auto',
      );
      expect(
        prompt,
        contains(
          '- read_file(path*: string, offset?: integer, mode?: enum(text|binary)) — Read a file from disk. Supports offset and limit.',
        ),
      );
      expect(prompt, isNot(contains('very long description')));
    });
  });

  group('UnifiedStreamParser.stitchContinuation', () {
    test('deduplicates overlapping anchor suffix when stitching continuation', () {
      final stitched = UnifiedStreamParser.stitchContinuation(
        '{"name":"write","arguments":{"content":"line1\\nline2',
        'line2\\nline3"}}</tool_call>',
      );
      expect(
        stitched,
        '{"name":"write","arguments":{"content":"line1\\nline2\\nline3"}}</tool_call>',
      );
    });

    test('appends cleanly when continuation has no overlap', () {
      final stitched = UnifiedStreamParser.stitchContinuation(
        '{"name":"write","arguments":{"content":"abc',
        'def"}}</tool_call>',
      );
      expect(
        stitched,
        '{"name":"write","arguments":{"content":"abcdef"}}</tool_call>',
      );
    });
  });
}
