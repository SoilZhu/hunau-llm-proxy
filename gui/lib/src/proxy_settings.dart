import 'dart:convert';
import 'dart:io';

import 'package:chilleast_core/chilleast_core.dart';
import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';

/// Persisted GUI settings (intentionally excludes password plaintext).
class ProxySettings {
  const ProxySettings({
    this.username = '',
    this.rememberPassword = true,
    this.autoLogin = true,
    this.shareLan = false,
    this.port = 8787,
    this.proxyMode = CampusProxyMode.auto,
    this.conversationMode = ConversationMode.reuse,
    this.authEnabled = false,
    this.apiKey = '',
    this.toolEmulation = true,
    this.splitThinkTags = true,
    this.maxConcurrency = 4,
    this.maxEmptyRetries = 5,
    this.maxContinuations = 5,
    this.maxQueryChars = 58000,
    this.maxSingleToolResultChars = 8000,
  });

  final String username;
  final bool rememberPassword;
  final bool autoLogin;
  final bool shareLan;
  final int port;
  final CampusProxyMode proxyMode;
  final ConversationMode conversationMode;
  final bool authEnabled;
  final String apiKey;
  final bool toolEmulation;
  final bool splitThinkTags;
  final int maxConcurrency;
  final int maxEmptyRetries;
  final int maxContinuations;
  final int maxQueryChars;
  final int maxSingleToolResultChars;

  String get bindHost => shareLan ? '0.0.0.0' : '127.0.0.1';

  String? get effectiveApiKey {
    if (!authEnabled) return null;
    final trimmed = apiKey.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  ProxySettings copyWith({
    String? username,
    bool? rememberPassword,
    bool? autoLogin,
    bool? shareLan,
    int? port,
    CampusProxyMode? proxyMode,
    ConversationMode? conversationMode,
    bool? authEnabled,
    String? apiKey,
    bool? toolEmulation,
    bool? splitThinkTags,
    int? maxConcurrency,
    int? maxEmptyRetries,
    int? maxContinuations,
    int? maxQueryChars,
    int? maxSingleToolResultChars,
  }) {
    return ProxySettings(
      username: username ?? this.username,
      rememberPassword: rememberPassword ?? this.rememberPassword,
      autoLogin: autoLogin ?? this.autoLogin,
      shareLan: shareLan ?? this.shareLan,
      port: port ?? this.port,
      proxyMode: proxyMode ?? this.proxyMode,
      conversationMode: conversationMode ?? this.conversationMode,
      authEnabled: authEnabled ?? this.authEnabled,
      apiKey: apiKey ?? this.apiKey,
      toolEmulation: toolEmulation ?? this.toolEmulation,
      splitThinkTags: splitThinkTags ?? this.splitThinkTags,
      maxConcurrency: maxConcurrency ?? this.maxConcurrency,
      maxEmptyRetries: maxEmptyRetries ?? this.maxEmptyRetries,
      maxContinuations: maxContinuations ?? this.maxContinuations,
      maxQueryChars: maxQueryChars ?? this.maxQueryChars,
      maxSingleToolResultChars:
          maxSingleToolResultChars ?? this.maxSingleToolResultChars,
    );
  }

  Map<String, dynamic> toJson() => {
        'username': username,
        'rememberPassword': rememberPassword,
        'autoLogin': autoLogin,
        'shareLan': shareLan,
        'port': port,
        'proxyMode': proxyMode.storageValue,
        'conversationMode': conversationMode.name,
        'authEnabled': authEnabled,
        'apiKey': apiKey,
        'toolEmulation': toolEmulation,
        'splitThinkTags': splitThinkTags,
        'maxConcurrency': maxConcurrency,
        'maxEmptyRetries': maxEmptyRetries,
        'maxContinuations': maxContinuations,
        'maxQueryChars': maxQueryChars,
        'maxSingleToolResultChars': maxSingleToolResultChars,
      };

  factory ProxySettings.fromJson(Map<String, dynamic> json) {
    final modeRaw = (json['proxyMode'] ?? 'auto').toString().toLowerCase();
    final proxyMode = switch (modeRaw) {
      'direct' => CampusProxyMode.direct,
      'webvpn' => CampusProxyMode.webvpn,
      _ => CampusProxyMode.auto,
    };
    final convRaw = (json['conversationMode'] ?? 'reuse').toString().toLowerCase();
    final conversationMode =
        convRaw == 'stateless' ? ConversationMode.stateless : ConversationMode.reuse;

    return ProxySettings(
      username: (json['username'] ?? '').toString(),
      rememberPassword: json['rememberPassword'] != false,
      autoLogin: json['autoLogin'] != false,
      shareLan: json['shareLan'] == true,
      port: _asInt(json['port'], 8787).clamp(1, 65535),
      proxyMode: proxyMode,
      conversationMode: conversationMode,
      authEnabled: json['authEnabled'] == true,
      apiKey: (json['apiKey'] ?? '').toString(),
      toolEmulation: json['toolEmulation'] != false,
      splitThinkTags: json['splitThinkTags'] != false,
      maxConcurrency: _asInt(json['maxConcurrency'], 4).clamp(1, 32),
      maxEmptyRetries: _asInt(json['maxEmptyRetries'], 5).clamp(0, 10),
      maxContinuations: _asInt(json['maxContinuations'], 5).clamp(0, 10),
      maxQueryChars: _asInt(json['maxQueryChars'], 58000).clamp(2000, 65000),
      maxSingleToolResultChars:
          _asInt(json['maxSingleToolResultChars'], 8000).clamp(500, 50000),
    );
  }

  static int _asInt(dynamic raw, int fallback) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw) ?? fallback;
    return fallback;
  }
}

class ProxySettingsStore {
  ProxySettingsStore({File? file}) : _file = file ?? defaultFile();

  final File _file;

  static File defaultFile() {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    return File('$home/.config/hunau-llm-proxy/settings.json');
  }

  static File defaultSessionFile() {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    return File('$home/.config/hunau-llm-proxy/session.json');
  }

  Future<ProxySettings> load() async {
    try {
      if (!await _file.exists()) return const ProxySettings();
      final decoded = jsonDecode(await _file.readAsString());
      if (decoded is Map) {
        return ProxySettings.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // Fall back to defaults if file is corrupted.
    }
    return const ProxySettings();
  }

  Future<void> save(ProxySettings settings) async {
    await _file.parent.create(recursive: true);
    await _file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(settings.toJson()),
    );
  }
}
