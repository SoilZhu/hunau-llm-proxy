import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:test/test.dart';

void main() {
  group('ContextBudgetManager', () {
    test('truncates oversized tool output head+tail before dropping turns', () {
      const manager = ContextBudgetManager(
        ContextBudgetConfig(
          maxQueryChars: 1200,
          maxSingleToolResultChars: 500,
          minRecentMessages: 2,
        ),
      );
      final bigTool = 'HEAD_${'x' * 2000}_TAIL';
      final result = manager.fit(
        messages: [
          const OpenAiMessage(role: 'system', content: 'sys rule'),
          const OpenAiMessage(role: 'user', content: 'run tool'),
          OpenAiMessage(role: 'tool', toolCallId: 'c1', content: bigTool),
          const OpenAiMessage(role: 'user', content: 'summarize'),
        ],
        protocolBlock: '[Tools]\n...',
        measureSerialized: (msgs) => OpenAiAdapter.formatMessages(msgs).length,
      );

      expect(result.breakdown.totalChars, lessThanOrEqualTo(1200));
      expect(result.breakdown.truncatedMessages, greaterThanOrEqualTo(1));
      expect(result.breakdown.droppedMessages, 0);
      final toolMsg = result.messages.firstWhere((m) => m.role == 'tool');
      expect(toolMsg.content, contains('HEAD_'));
      expect(toolMsg.content, contains('_TAIL'));
      expect(toolMsg.content, contains('truncated'));
    });

    test('drops oldest non-system turns while preserving system and tail', () {
      const manager = ContextBudgetManager(
        ContextBudgetConfig(
          maxQueryChars: 600,
          maxSingleToolResultChars: 200,
          minRecentMessages: 2,
        ),
      );
      final result = manager.fit(
        messages: [
          const OpenAiMessage(role: 'system', content: 'CORE SYSTEM'),
          for (var i = 0; i < 10; i++)
            OpenAiMessage(role: 'user', content: 'turn-$i ${'a' * 120}'),
          const OpenAiMessage(role: 'user', content: 'FINAL USER QUESTION'),
        ],
        protocolBlock: '',
        measureSerialized: (msgs) => OpenAiAdapter.formatMessages(msgs).length,
      );

      expect(result.breakdown.totalChars, lessThanOrEqualTo(600));
      expect(result.breakdown.droppedMessages, greaterThan(0));
      expect(result.messages.first.role, 'system');
      expect(result.messages.last.content, 'FINAL USER QUESTION');
    });
  });
}
