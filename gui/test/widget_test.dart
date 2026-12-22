import 'package:chilleast_core/chilleast_core.dart';
import 'package:hunau_llm_gui/main.dart';
import 'package:hunau_llm_gui/src/proxy_settings.dart';
import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ProxySettings round-trips JSON cleanly', () {
    const original = ProxySettings(
      username: '20240001',
      shareLan: true,
      port: 9000,
      proxyMode: CampusProxyMode.webvpn,
      conversationMode: ConversationMode.stateless,
      authEnabled: true,
      apiKey: 'sk-test',
      maxEmptyRetries: 4,
      maxContinuations: 3,
    );

    final decoded = ProxySettings.fromJson(original.toJson());
    expect(decoded.username, '20240001');
    expect(decoded.shareLan, isTrue);
    expect(decoded.bindHost, '0.0.0.0');
    expect(decoded.port, 9000);
    expect(decoded.proxyMode, CampusProxyMode.webvpn);
    expect(decoded.conversationMode, ConversationMode.stateless);
    expect(decoded.effectiveApiKey, 'sk-test');
    expect(decoded.maxEmptyRetries, 4);
    expect(decoded.maxContinuations, 3);
  });

  testWidgets('App renders main title', (WidgetTester tester) async {
    await tester.pumpWidget(const HunauLlmApp());
    expect(find.text('HUNAU LLM 代理'), findsOneWidget);
  });
}
