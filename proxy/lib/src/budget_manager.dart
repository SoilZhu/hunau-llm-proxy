import 'tool_models.dart';

/// Hard budget configuration for Dify's single-`query` input limit.
class ContextBudgetConfig {
  const ContextBudgetConfig({
    this.maxQueryChars = 58000,
    this.maxSingleToolResultChars = 8000,
    this.minRecentMessages = 2,
  });

  /// Safety ceiling below HUNAU Dify's ~65k char cliff.
  final int maxQueryChars;

  /// Soft ceiling per `role: "tool"` message before head+tail truncation.
  final int maxSingleToolResultChars;

  /// Minimum number of trailing non-system messages preserved.
  final int minRecentMessages;
}

/// Accounting breakdown returned by [ContextBudgetManager.fit].
class BudgetBreakdown {
  const BudgetBreakdown({
    required this.protocolChars,
    required this.systemChars,
    required this.historyChars,
    required this.totalChars,
    required this.truncatedMessages,
    required this.droppedMessages,
  });

  final int protocolChars;
  final int systemChars;
  final int historyChars;
  final int totalChars;
  final int truncatedMessages;
  final int droppedMessages;

  String toLogString() =>
      'proto=$protocolChars,sys=$systemChars,hist=$historyChars,'
      'total=$totalChars,trunc=$truncatedMessages,drop=$droppedMessages';
}

class BudgetedPrompt {
  const BudgetedPrompt({
    required this.messages,
    required this.protocolBlock,
    required this.breakdown,
  });

  final List<OpenAiMessage> messages;
  final String protocolBlock;
  final BudgetBreakdown breakdown;
}

/// Enforces a hard character budget on outgoing Dify `query` strings using
/// priority-preserving truncation (tool outputs first, oldest turns next).
class ContextBudgetManager {
  const ContextBudgetManager([this.config = const ContextBudgetConfig()]);

  final ContextBudgetConfig config;

  BudgetedPrompt fit({
    required List<OpenAiMessage> messages,
    required String protocolBlock,
    required int Function(List<OpenAiMessage>) measureSerialized,
  }) {
    final maxChars = config.maxQueryChars;
    final protocolOverhead = protocolBlock.isEmpty ? 0 : protocolBlock.length + 2;

    if (maxChars <= 0) {
      final sysChars = _roleChars(messages, 'system');
      final histChars = _nonSystemChars(messages);
      return BudgetedPrompt(
        messages: messages,
        protocolBlock: protocolBlock,
        breakdown: BudgetBreakdown(
          protocolChars: protocolBlock.length,
          systemChars: sysChars,
          historyChars: histChars,
          totalChars: protocolOverhead + measureSerialized(messages),
          truncatedMessages: 0,
          droppedMessages: 0,
        ),
      );
    }

    var working = List<OpenAiMessage>.from(messages);
    var truncated = 0;
    var dropped = 0;

    int totalLength() => protocolOverhead + measureSerialized(working);

    // Step 1: cap oversized single tool outputs proactively if over budget
    // (or significantly exceeding maxSingleToolResultChars).
    if (totalLength() > maxChars) {
      for (var i = 0; i < working.length; i++) {
        final msg = working[i];
        if (msg.role == 'tool' &&
            msg.content.length > config.maxSingleToolResultChars) {
          working[i] = msg.copyWith(
            content: truncateHeadTail(
              msg.content,
              maxChars: config.maxSingleToolResultChars,
            ),
          );
          truncated++;
        }
      }
    }

    // Step 2: if still over budget, compress oldest non-system messages
    // (prioritizing tool results, leaving the final message untouched until last).
    if (totalLength() > maxChars) {
      const targetStops = <int>[2000, 800, 250];
      for (final cap in targetStops) {
        if (totalLength() <= maxChars) break;
        for (var i = 0; i < working.length - 1; i++) {
          final msg = working[i];
          if (msg.role == 'system') continue;
          if (msg.content.length > cap) {
            working[i] = msg.copyWith(
              content: truncateHeadTail(msg.content, maxChars: cap),
            );
            truncated++;
            if (totalLength() <= maxChars) break;
          }
        }
      }
    }

    // Step 3: if still over budget, drop oldest non-system messages while
    // retaining all system messages and at least `minRecentMessages` tail items.
    while (totalLength() > maxChars) {
      final nonSystemIndices = <int>[];
      for (var i = 0; i < working.length; i++) {
        if (working[i].role != 'system') nonSystemIndices.add(i);
      }
      if (nonSystemIndices.length <= config.minRecentMessages ||
          nonSystemIndices.length <= 1) {
        break;
      }
      working.removeAt(nonSystemIndices.first);
      dropped++;
    }

    // Step 4: last-resort truncation of oversized system message or final message.
    if (totalLength() > maxChars) {
      final overflow = totalLength() - maxChars;
      // Prefer truncating system messages if there is a non-system message.
      for (var i = 0; i < working.length; i++) {
        if (working[i].role == 'system' && working[i].content.length > 500) {
          final newMax = (working[i].content.length - overflow)
              .clamp(400, working[i].content.length);
          if (newMax < working[i].content.length) {
            working[i] = working[i].copyWith(
              content: truncateHeadTail(working[i].content, maxChars: newMax),
            );
            truncated++;
          }
        }
        if (totalLength() <= maxChars) break;
      }
    }

    if (totalLength() > maxChars && working.isNotEmpty) {
      final lastIdx = working.length - 1;
      final overflow = totalLength() - maxChars;
      final newMax = (working[lastIdx].content.length - overflow)
          .clamp(120, working[lastIdx].content.length);
      if (newMax < working[lastIdx].content.length) {
        working[lastIdx] = working[lastIdx].copyWith(
          content: truncateHeadTail(working[lastIdx].content, maxChars: newMax),
        );
        truncated++;
      }
    }

    final finalTotal = totalLength();
    return BudgetedPrompt(
      messages: working,
      protocolBlock: protocolBlock,
      breakdown: BudgetBreakdown(
        protocolChars: protocolBlock.length,
        systemChars: _roleChars(working, 'system'),
        historyChars: _nonSystemChars(working),
        totalChars: finalTotal,
        truncatedMessages: truncated,
        droppedMessages: dropped,
      ),
    );
  }

  /// Truncates [text] preserving the head (65%) and tail (30%) so error
  /// messages and summaries at the end survive.
  static String truncateHeadTail(String text, {required int maxChars}) {
    if (text.length <= maxChars) return text;
    if (maxChars <= 64) return text.substring(0, maxChars);

    final markerTemplate = '\n...[truncated ${text.length} chars]...\n';
    final usable = maxChars - markerTemplate.length;
    if (usable <= 40) return text.substring(0, maxChars);

    final headLen = (usable * 0.65).floor();
    final tailLen = usable - headLen;
    final omitted = text.length - headLen - tailLen;
    final marker = '\n...[truncated $omitted chars]...\n';
    return '${text.substring(0, headLen)}$marker${text.substring(text.length - tailLen)}';
  }

  static int _roleChars(List<OpenAiMessage> messages, String role) {
    var sum = 0;
    for (final m in messages) {
      if (m.role == role) sum += m.content.length;
    }
    return sum;
  }

  static int _nonSystemChars(List<OpenAiMessage> messages) {
    var sum = 0;
    for (final m in messages) {
      if (m.role != 'system') sum += m.content.length;
    }
    return sum;
  }
}
