import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:chilleast_core/chilleast_core.dart';
import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:flutter/foundation.dart';

import 'keyring_credential_store.dart';
import 'proxy_settings.dart';

class ProxyLogEntry {
  const ProxyLogEntry({
    required this.timestamp,
    required this.level,
    required this.message,
  });

  final DateTime timestamp;
  final CampusLogLevel level;
  final String message;

  String get formattedTime =>
      '${timestamp.hour.toString().padLeft(2, '0')}:'
      '${timestamp.minute.toString().padLeft(2, '0')}:'
      '${timestamp.second.toString().padLeft(2, '0')}';
}

enum ProxyRunState {
  stopped,
  starting,
  running,
  stopping,
}

class ProxyAppController extends ChangeNotifier {
  ProxyAppController({
    ProxySettingsStore? settingsStore,
    KeyringCredentialStore? credentialStore,
    File? sessionFile,
  })  : _settingsStore = settingsStore ?? ProxySettingsStore(),
        _credentialStore = credentialStore ?? KeyringCredentialStore(),
        _sessionFile = sessionFile ?? ProxySettingsStore.defaultSessionFile();

  final ProxySettingsStore _settingsStore;
  final KeyringCredentialStore _credentialStore;
  final File _sessionFile;

  ProxySettings _settings = const ProxySettings();
  ProxyRunState _runState = ProxyRunState.stopped;
  bool _initialized = false;
  bool _authenticated = false;
  bool _busyAuth = false;
  bool _busyPing = false;
  String? _lastError;
  String? _lastPingSummary;
  List<String> _lanAddresses = const [];
  final List<ProxyLogEntry> _logs = <ProxyLogEntry>[];
  static const int _maxLogs = 250;

  CampusApi? _api;
  WebVpnProxyController? _proxyController;
  DeepSeekOpenAiProxyServer? _server;
  Timer? _statusTimer;

  ProxySettings get settings => _settings;
  ProxyRunState get runState => _runState;
  bool get isInitialized => _initialized;
  bool get isRunning => _runState == ProxyRunState.running;
  bool get isBusy =>
      _runState == ProxyRunState.starting ||
      _runState == ProxyRunState.stopping ||
      _busyAuth;
  bool get isBusyPing => _busyPing;
  bool get isAuthenticated => _authenticated;
  bool get isWebVpnActive => _proxyController?.isWebVpnActive ?? false;
  int get activeRequests => _server?.activeRequests ?? 0;
  int get queuedRequests => _server?.queuedRequests ?? 0;
  int get cachedConversations => _server?.cachedConversations ?? 0;
  int get boundPort => _server?.boundPort ?? _settings.port;
  String? get lastError => _lastError;
  String? get lastPingSummary => _lastPingSummary;
  List<String> get lanAddresses => _lanAddresses;
  List<ProxyLogEntry> get logs => List.unmodifiable(_logs);

  String get localBaseUrl => 'http://127.0.0.1:$boundPort/v1';

  List<String> get lanBaseUrls =>
      _lanAddresses.map((ip) => 'http://$ip:$boundPort/v1').toList();

  String? get savedPassword => _credentialStore.cached?.password;

  Future<void> init() async {
    if (_initialized) return;
    _settings = await _settingsStore.load();
    await refreshLanAddresses();
    final saved = await _credentialStore.readCredentials();
    if (saved != null && _settings.username.isEmpty) {
      _settings = _settings.copyWith(username: saved.username);
    }
    _initialized = true;
    _appendLog(
      CampusLogLevel.info,
      'Loaded settings (session: ${_sessionFile.path}'
      '${saved != null ? ', keyring: ${saved.username}' : ''})',
    );
    notifyListeners();

    if (_settings.autoLogin && saved != null && saved.isValid) {
      unawaited(
        login(
          username: saved.username,
          password: saved.password,
          maxAttempts: 3,
        ),
      );
    }
  }

  void _appendLog(CampusLogLevel level, String message) {
    _logs.add(
      ProxyLogEntry(
        timestamp: DateTime.now(),
        level: level,
        message: message,
      ),
    );
    if (_logs.length > _maxLogs) {
      _logs.removeRange(0, _logs.length - _maxLogs);
    }
    notifyListeners();
  }

  void clearLogs() {
    _logs.clear();
    notifyListeners();
  }

  Future<void> updateSettings(ProxySettings next) async {
    _settings = next;
    await _settingsStore.save(next);
    final pc = _proxyController;
    if (pc != null && pc.mode != next.proxyMode) {
      pc.setMode(next.proxyMode);
    }
    notifyListeners();
  }

  String generateRandomApiKey() {
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    final raw = base64UrlEncode(bytes).replaceAll('=', '');
    return 'sk-hunau-$raw';
  }

  Future<void> refreshLanAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final ips = <String>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.address.startsWith('169.254.')) {
            ips.add(addr.address);
          }
        }
      }
      _lanAddresses = ips;
    } catch (_) {
      _lanAddresses = const [];
    }
    notifyListeners();
  }

  CampusApi _ensureApi() {
    if (_api != null) {
      return _api!;
    }
    final kvStore = FileKeyValueStore(file: _sessionFile);
    final pc = WebVpnProxyController(
      mode: _settings.proxyMode,
      logger: _appendLog,
    );
    final api = CampusApi(
      keyValueStore: kvStore,
      authGateway: HunauAuthGateway(),
      credentialStore: _credentialStore,
      proxyController: pc,
      logger: _appendLog,
    );
    _proxyController = pc;
    _api = api;
    return api;
  }

  Future<void> login({
    required String username,
    required String password,
    int maxAttempts = 3,
  }) async {
    final trimmedUser = username.trim();
    if (trimmedUser.isEmpty || password.isEmpty) {
      _lastError = '请输入学号和密码';
      notifyListeners();
      return;
    }
    _busyAuth = true;
    _lastError = null;
    notifyListeners();

    try {
      await updateSettings(_settings.copyWith(username: trimmedUser));
      final creds = CampusCredentials(username: trimmedUser, password: password);
      if (_settings.rememberPassword) {
        await _credentialStore.saveCredentials(creds);
      } else {
        await _credentialStore.clearCredentials();
      }

      final api = _ensureApi();
      Object? lastErr;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        try {
          await api.ensureAuthenticated(force: attempt > 1 || !_authenticated);
          await api.deepseek.ensureToken(forceRefresh: true);
          _authenticated = true;
          _lastError = null;
          _appendLog(
            CampusLogLevel.info,
            'Login OK for $trimmedUser (webvpn_active=$isWebVpnActive'
            '${attempt > 1 ? ', attempt=$attempt' : ''})',
          );
          return;
        } catch (e) {
          lastErr = e;
          _authenticated = false;
          if (attempt < maxAttempts) {
            _appendLog(
              CampusLogLevel.warning,
              'Login attempt $attempt/$maxAttempts failed ($e), retrying...',
            );
            await Future<void>.delayed(Duration(seconds: attempt));
          }
        }
      }
      _lastError = '登录失败：$lastErr';
      _appendLog(CampusLogLevel.error, _lastError!);
    } finally {
      _busyAuth = false;
      notifyListeners();
    }
  }

  Future<void> clearSession() async {
    _busyAuth = true;
    _lastError = null;
    notifyListeners();
    try {
      if (_api != null) {
        await _api!.logout(clearCredentials: true);
      } else {
        await _credentialStore.clearCredentials();
        if (await _sessionFile.exists()) {
          await _sessionFile.delete();
        }
      }
      _authenticated = false;
      _appendLog(CampusLogLevel.info, 'Cleared session cookies and saved password.');
    } catch (e) {
      _lastError = '清理会话失败：$e';
      _appendLog(CampusLogLevel.error, _lastError!);
    } finally {
      _busyAuth = false;
      notifyListeners();
    }
  }

  Future<void> reprobeDirectRoute() async {
    final pc = _proxyController;
    final api = _api;
    if (pc == null || api == null) {
      _appendLog(CampusLogLevel.info, 'Start proxy or login first to probe route.');
      return;
    }
    if (pc.mode == CampusProxyMode.auto) {
      pc.resetAutoFallback();
    }
    try {
      await api.deepseek.ensureToken(forceRefresh: true);
      _authenticated = true;
      _appendLog(
        CampusLogLevel.info,
        'Route probe done (webvpn_active=${pc.isWebVpnActive})',
      );
    } catch (e) {
      _appendLog(CampusLogLevel.warning, 'Route probe failed: $e');
    }
    notifyListeners();
  }

  void clearConversationCache() {
    _server?.clearConversationCache();
    _appendLog(CampusLogLevel.info, 'Cleared in-memory conversation cache.');
    notifyListeners();
  }

  Future<void> startProxy({String? password}) async {
    if (_runState == ProxyRunState.running ||
        _runState == ProxyRunState.starting) {
      return;
    }
    _runState = ProxyRunState.starting;
    _lastError = null;
    notifyListeners();

    try {
      await refreshLanAddresses();
      final user = _settings.username.trim();
      if (user.isNotEmpty && password != null && password.isNotEmpty) {
        final creds = CampusCredentials(username: user, password: password);
        if (_settings.rememberPassword) {
          await _credentialStore.saveCredentials(creds);
        }
      }
      final api = _ensureApi();
      _proxyController?.setMode(_settings.proxyMode);

      _appendLog(
        CampusLogLevel.info,
        'Probing SSO & DeepSeek token (mode=${_settings.proxyMode.storageValue})...',
      );
      try {
        await api.ensureAuthenticated();
        await api.deepseek.ensureToken(forceRefresh: true);
        _authenticated = true;
        _appendLog(
          CampusLogLevel.info,
          'DeepSeek token ready (webvpn_active=$isWebVpnActive)',
        );
      } catch (e) {
        _authenticated = false;
        _appendLog(
          CampusLogLevel.warning,
          'Startup auth/token probe failed ($e); server will still start.',
        );
      }

      final server = DeepSeekOpenAiProxyServer(
        gateway: api.deepseek,
        proxyController: _proxyController,
        host: _settings.bindHost,
        port: _settings.port,
        apiKey: _settings.effectiveApiKey,
        splitThinkTags: _settings.splitThinkTags,
        toolEmulationEnabled: _settings.toolEmulation,
        maxConcurrentRequests: _settings.maxConcurrency,
        maxQueryChars: _settings.maxQueryChars,
        maxSingleToolResultChars: _settings.maxSingleToolResultChars,
        maxEmptyRetries: _settings.maxEmptyRetries,
        maxContinuations: _settings.maxContinuations,
        conversationMode: _settings.conversationMode,
        logger: _appendLog,
      );
      await server.start();
      _server = server;
      _runState = ProxyRunState.running;
      _statusTimer?.cancel();
      _statusTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => notifyListeners(),
      );
      _appendLog(
        CampusLogLevel.info,
        'Listening on http://${_settings.bindHost}:${server.boundPort}/v1 '
        '(shareLan=${_settings.shareLan}, auth=${_settings.effectiveApiKey != null})',
      );
    } catch (e) {
      _runState = ProxyRunState.stopped;
      _lastError = '启动失败：$e';
      _appendLog(CampusLogLevel.error, _lastError!);
    } finally {
      notifyListeners();
    }
  }

  Future<void> stopProxy() async {
    if (_runState == ProxyRunState.stopped ||
        _runState == ProxyRunState.stopping) {
      return;
    }
    _runState = ProxyRunState.stopping;
    _statusTimer?.cancel();
    _statusTimer = null;
    notifyListeners();

    try {
      await _server?.close(force: true);
      _server = null;
      _appendLog(CampusLogLevel.info, 'Proxy stopped.');
    } catch (e) {
      _appendLog(CampusLogLevel.warning, 'Stop error: $e');
    } finally {
      _runState = ProxyRunState.stopped;
      notifyListeners();
    }
  }

  Future<void> pingProxy() async {
    if (!isRunning || _busyPing) return;
    _busyPing = true;
    _lastPingSummary = null;
    notifyListeners();
    final client = HttpClient();
    final sw = Stopwatch()..start();
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$boundPort/v1/chat/completions'),
      );
      req.headers.contentType = ContentType.json;
      final key = _settings.effectiveApiKey;
      if (key != null) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      }
      req.write(jsonEncode({
        'model': OpenAiAdapter.defaultModelId,
        'stream': false,
        'messages': [
          {'role': 'user', 'content': '只回复：pong'},
        ],
      }));
      final resp = await req.close().timeout(const Duration(seconds: 30));
      final bodyText = await utf8.decoder.bind(resp).join();
      sw.stop();
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(bodyText) as Map;
        final content =
            ((((decoded['choices'] as List).first as Map)['message'] as Map)['content'] ??
                    '')
                .toString()
                .trim();
        _lastPingSummary =
            'OK (${sw.elapsedMilliseconds}ms · ${isWebVpnActive ? "WebVPN" : "直连"}): $content';
      } else {
        _lastPingSummary = 'HTTP ${resp.statusCode}: $bodyText';
      }
    } catch (e) {
      _lastPingSummary = '测通失败：$e';
    } finally {
      client.close(force: true);
      _busyPing = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    unawaited(_server?.close(force: true));
    _api?.sessionDio.dio.close(force: true);
    super.dispose();
  }
}
