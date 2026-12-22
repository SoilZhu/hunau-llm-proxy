/// Lightweight heuristic token estimator for mixed CJK + ASCII/code text.
///
/// Used to populate OpenAI-compatible `usage` fields since HUNAU's Dify WebApp
/// API does not return exact tokenizer counts.
class TokenEstimator {
  const TokenEstimator._();

  /// Estimates the number of tokens in [text].
  static int estimateText(String text) {
    if (text.isEmpty) return 0;
    var cjkChars = 0;
    var otherChars = 0;

    for (final rune in text.runes) {
      if (_isCjk(rune)) {
        cjkChars++;
      } else {
        otherChars++;
      }
    }

    // Rough heuristic: CJK ≈ 1.3 tokens/char, ASCII/Latin/code ≈ 1 token per 3.8 chars.
    final estimate = (cjkChars * 1.3) + (otherChars / 3.8);
    return estimate.ceil().clamp(1, 1 << 30);
  }

  /// Builds an OpenAI-compatible `usage` map.
  static Map<String, int> estimateUsage({
    required String prompt,
    required String completion,
  }) {
    final promptTokens = estimateText(prompt);
    final completionTokens = estimateText(completion);
    return {
      'prompt_tokens': promptTokens,
      'completion_tokens': completionTokens,
      'total_tokens': promptTokens + completionTokens,
    };
  }

  static bool _isCjk(int rune) {
    return (rune >= 0x4E00 && rune <= 0x9FFF) || // CJK Unified Ideographs
        (rune >= 0x3400 && rune <= 0x4DBF) || // CJK Extension A
        (rune >= 0x3000 && rune <= 0x303F) || // CJK Symbols and Punctuation
        (rune >= 0xFF00 && rune <= 0xFFEF) || // Fullwidth Forms
        (rune >= 0x3040 && rune <= 0x30FF) || // Hiragana & Katakana
        (rune >= 0xAC00 && rune <= 0xD7AF); // Hangul
  }
}
