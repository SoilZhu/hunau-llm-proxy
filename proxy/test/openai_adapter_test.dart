import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:test/test.dart';

void main() {
  group('OpenAiAdapter', () {
    test('formats single user message without role tag', () {
      final req = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'messages': [
          {'role': 'user', 'content': '你好'},
        ],
      });

      final adapter = OpenAiAdapter();
      final call = adapter.prepareCall(req);
      expect(call.query, '你好');
      expect(call.conversationId, isEmpty);
    });

    test('formats multi-turn messages with role tags in stateless mode', () {
      final req = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'messages': [
          {'role': 'system', 'content': 'You are concise.'},
          {'role': 'user', 'content': 'Hi'},
          {'role': 'assistant', 'content': 'Hello!'},
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Next question'},
            ],
          },
        ],
      });

      final adapter = OpenAiAdapter(conversationMode: ConversationMode.stateless);
      final call = adapter.prepareCall(req);
      expect(call.query, contains('[System]\nYou are concise.'));
      expect(call.query, contains('[User]\nHi'));
      expect(call.query, contains('[Assistant]\nHello!'));
      expect(call.query, endsWith('[User]\nNext question'));
    });

    test('reuses conversation_id when history prefix matches in reuse mode', () {
      final adapter = OpenAiAdapter(conversationMode: ConversationMode.reuse);

      final turn1 = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'messages': [
          {'role': 'user', 'content': 'first'},
        ],
      });
      final call1 = adapter.prepareCall(turn1);
      expect(call1.reusedConversation, isFalse);
      adapter.recordCompletion(
        call: call1,
        conversationId: 'conv-abc',
        messageId: 'msg-1',
        assistantContent: 'first reply',
      );

      final turn2 = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'messages': [
          {'role': 'user', 'content': 'first'},
          {'role': 'assistant', 'content': 'first reply'},
          {'role': 'user', 'content': 'second'},
        ],
      });
      final call2 = adapter.prepareCall(turn2);
      expect(call2.reusedConversation, isTrue);
      expect(call2.conversationId, 'conv-abc');
      expect(call2.parentMessageId, 'msg-1');
      expect(call2.query, 'second');

      final rewritten = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'messages': [
          {'role': 'user', 'content': 'different'},
          {'role': 'assistant', 'content': 'first reply'},
          {'role': 'user', 'content': 'second'},
        ],
      });
      final call3 = adapter.prepareCall(rewritten);
      expect(call3.reusedConversation, isFalse);
      expect(call3.conversationId, isEmpty);
    });

    test('reuses conversation_id across multi-step tool-calling turns (delta only)', () {
      final adapter = OpenAiAdapter(conversationMode: ConversationMode.reuse);
      final tools = [
        {
          'type': 'function',
          'function': {
            'name': 'read_file',
            'parameters': {
              'type': 'object',
              'required': ['path'],
              'properties': {'path': {'type': 'string'}},
            },
          },
        },
      ];

      final turn1 = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'tools': tools,
        'messages': [
          {'role': 'system', 'content': 'sys'},
          {'role': 'user', 'content': 'inspect a.dart'},
        ],
      });
      final call1 = adapter.prepareCall(turn1);
      expect(call1.reusedConversation, isFalse);
      expect(call1.query, contains('[Tools]'));

      adapter.recordCompletion(
        call: call1,
        conversationId: 'conv-tool-1',
        messageId: 'msg-tool-1',
        assistantContent: '',
        toolCalls: const [
          OpenAiToolCall(
            id: 'call_1',
            name: 'read_file',
            argumentsJson: '{"path":"a.dart"}',
          ),
        ],
      );

      final turn2 = OpenAiChatRequest.fromJson({
        'model': 'hunau-llm',
        'tools': tools,
        'messages': [
          {'role': 'system', 'content': 'sys'},
          {'role': 'user', 'content': 'inspect a.dart'},
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_1',
                'type': 'function',
                'function': {
                  'name': 'read_file',
                  'arguments': '{"path":"a.dart"}',
                },
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_1',
            'content': 'void main() {}',
          },
        ],
      });
      final call2 = adapter.prepareCall(turn2);
      expect(call2.reusedConversation, isTrue);
      expect(call2.conversationId, 'conv-tool-1');
      expect(call2.parentMessageId, 'msg-tool-1');
      expect(call2.query, isNot(contains('[Tools]')));
      expect(call2.query, '[Tool Result:call_1]\nvoid main() {}');
      expect(call2.fullPromptText, contains('[Tools]'));
      expect(call2.fullPromptText, contains('inspect a.dart'));
    });
  });
}
