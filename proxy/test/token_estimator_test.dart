import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:test/test.dart';

void main() {
  group('TokenEstimator', () {
    test('returns 0 for empty string', () {
      expect(TokenEstimator.estimateText(''), 0);
    });

    test('estimates CJK and ASCII text sensibly', () {
      final en = TokenEstimator.estimateText('Hello world, this is a test.');
      final zh = TokenEstimator.estimateText('你好世界，这是一段测试文本。');
      expect(en, greaterThan(4));
      expect(zh, greaterThan(10));

      final usage = TokenEstimator.estimateUsage(
        prompt: 'question',
        completion: 'answer',
      );
      expect(usage['total_tokens'],
          usage['prompt_tokens']! + usage['completion_tokens']!);
    });
  });
}
