import 'dart:async';
import 'dart:io';

import 'package:chilleast_core/chilleast_core.dart';
import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';

class _CliConfig {
  _CliConfig({
    required this.host,
    required this.port,
    required this.proxyMode,
    required this.conversationMode,
    required this.splitThinkTags,
    required this.toolEmulationEnabled,
    required this.maxConcurrency,
    required this.maxQueryChars,
    required this.maxSingleToolResultChars,
    required this.maxEmptyRetries,
    required this.maxContinuations,
    required this.sessionFile,
    this.apiKey,
    this.username,
    this.password,
  });

  final String host;
  final int port;
  final CampusProxyMode proxyMode;
  final ConversationMode conversationMode;
  final bool splitThinkTags;
  final bool toolEmulationEnabled;
  final int maxConcurrency;
  final int maxQueryChars;
  final int maxSingleToolResultChars;
  final int maxEmptyRetries;
  final int maxContinuations;
  final String sessionFile;
  final String? apiKey;
  final String? username;
  final String? password;
}

void _printUsage() {
  stdout.writeln('''
hunau_llm_proxy - Local OpenAI-compatible proxy for HUNAU LLM

Usage:
  dart run bin/server.dart [options]

Options:
  --host <addr>               Bind address (default: 127.0.0.1, env: PROXY_HOST)
  --port <port>               Bind port (default: 8787, env: PROXY_PORT)
  --mode <auto|direct|webvpn> Routing mode (default: auto, env: PROXY_MODE)
  --conversation-mode <mode>  reuse | stateless (default: reuse, env: PROXY_CONVERSATION_MODE)
  --api-key <key>             Optional Bearer API key (env: PROXY_API_KEY)
  --username <id>             Campus SSO username (env: HUNAU_LLM_USERNAME)
  --password <pw>             Campus SSO password (env: HUNAU_LLM_PASSWORD)
  --session-file <path>       Cookie/session JSON path (env: HUNAU_LLM_SESSION_FILE)
  --no-think-split            Keep <think>...</think> inline in content
  --no-tool-emulation         Disable prompt-emulated tools / tool_calls
  --max-concurrency <n>       Max parallel upstream requests (default: 4)
  --max-query-chars <n>       Hard char budget per Dify query (default: 58000)
  --max-tool-result-chars <n> Soft cap per tool result when over budget (default: 8000)
  --max-empty-retries <n>     Pre-header retries on empty/5xx stream (default: 2)
  --max-continuations <n>     Auto-stitch truncated <tool_call> up to N times (default: 5)
  -h, --help                  Show this help
''');
}

_CliConfig? _parseArgs(List<String> args) {
  final env = Platform.environment;
  var host = env['PROXY_HOST'] ?? '127.0.0.1';
  var port = int.tryParse(env['PROXY_PORT'] ?? '') ?? 8787;
  var modeRaw = (env['PROXY_MODE'] ?? 'auto').toLowerCase();
  var convRaw = (env['PROXY_CONVERSATION_MODE'] ?? 'reuse').toLowerCase();
  var splitThinkTags = true;
  var toolEmulationEnabled = true;
  var maxConcurrency = int.tryParse(env['PROXY_MAX_CONCURRENCY'] ?? '') ?? 4;
  var maxQueryChars = int.tryParse(env['PROXY_MAX_QUERY_CHARS'] ?? '') ?? 58000;
  var maxSingleToolResultChars =
      int.tryParse(env['PROXY_MAX_TOOL_RESULT_CHARS'] ?? '') ?? 8000;
  var maxEmptyRetries =
      int.tryParse(env['PROXY_MAX_EMPTY_RETRIES'] ?? '') ?? 2;
  var maxContinuations =
      int.tryParse(env['PROXY_MAX_CONTINUATIONS'] ?? '') ?? 5;
  String? apiKey = env['PROXY_API_KEY'];
  String? username = env['HUNAU_LLM_USERNAME'];
  String? password = env['HUNAU_LLM_PASSWORD'];
  final defaultSession = _defaultSessionPath();
  var sessionFile = env['HUNAU_LLM_SESSION_FILE'] ?? defaultSession;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    String nextValue() {
      if (i + 1 >= args.length) {
        throw FormatException('Missing value for $arg');
      }
      return args[++i];
    }

    switch (arg) {
      case '-h':
      case '--help':
        _printUsage();
        return null;
      case '--host':
        host = nextValue();
      case '--port':
        port = int.parse(nextValue());
      case '--mode':
        modeRaw = nextValue().toLowerCase();
      case '--conversation-mode':
        convRaw = nextValue().toLowerCase();
      case '--api-key':
        apiKey = nextValue();
      case '--username':
        username = nextValue();
      case '--password':
        password = nextValue();
      case '--session-file':
        sessionFile = nextValue();
      case '--no-think-split':
        splitThinkTags = false;
      case '--no-tool-emulation':
        toolEmulationEnabled = false;
      case '--max-concurrency':
        maxConcurrency = int.parse(nextValue());
      case '--max-query-chars':
        maxQueryChars = int.parse(nextValue());
      case '--max-tool-result-chars':
        maxSingleToolResultChars = int.parse(nextValue());
      case '--max-empty-retries':
        maxEmptyRetries = int.parse(nextValue());
      case '--max-continuations':
        maxContinuations = int.parse(nextValue());
      default:
        throw FormatException('Unknown argument: $arg');
    }
  }

  final proxyMode = switch (modeRaw) {
    'direct' => CampusProxyMode.direct,
    'webvpn' => CampusProxyMode.webvpn,
    'auto' => CampusProxyMode.auto,
    _ => throw FormatException('Invalid --mode: $modeRaw'),
  };

  final conversationMode = switch (convRaw) {
    'reuse' => ConversationMode.reuse,
    'stateless' => ConversationMode.stateless,
    _ => throw FormatException('Invalid --conversation-mode: $convRaw'),
  };

  return _CliConfig(
    host: host,
    port: port,
    proxyMode: proxyMode,
    conversationMode: conversationMode,
    splitThinkTags: splitThinkTags,
    toolEmulationEnabled: toolEmulationEnabled,
    maxConcurrency: maxConcurrency,
    maxQueryChars: maxQueryChars,
    maxSingleToolResultChars: maxSingleToolResultChars,
    maxEmptyRetries: maxEmptyRetries,
    maxContinuations: maxContinuations,
    sessionFile: sessionFile,
    apiKey: apiKey != null && apiKey.trim().isNotEmpty ? apiKey.trim() : null,
    username: username,
    password: password,
  );
}

String _defaultSessionPath() {
  final home = Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  return '$home/.config/hunau-llm-proxy/session.json';
}

void _log(CampusLogLevel level, String message) {
  final ts = DateTime.now().toIso8601String();
  stderr.writeln('[$ts] [${level.name.toUpperCase()}] $message');
}

Future<void> main(List<String> args) async {
  _CliConfig? config;
  try {
    config = _parseArgs(args);
  } catch (e) {
    stderr.writeln('Error: $e');
    _printUsage();
    exitCode = 64;
    return;
  }
  if (config == null) return;

  final cliCreds = (config.username != null && config.password != null)
      ? CampusCredentials(username: config.username!, password: config.password!)
      : null;

  final resolved = await TieredCredentialSource(
    cli: cliCreds,
    environment: const {},
    keyring: const CommandKeyringReader(service: 'hunau-llm-proxy'),
  ).resolve();

  if (resolved == null) {
    _log(
      CampusLogLevel.warning,
      'No credentials found via CLI/env/keyring; will rely on persisted session cookies only.',
    );
  } else {
    _log(
      CampusLogLevel.info,
      'Loaded credentials for ${resolved.credentials.username} from ${resolved.source.name}',
    );
  }

  final kvStore = FileKeyValueStore(file: File(config.sessionFile));
  final proxyController = WebVpnProxyController(
    mode: config.proxyMode,
    logger: _log,
  );

  final api = CampusApi(
    keyValueStore: kvStore,
    authGateway: HunauAuthGateway(),
    credentialStore: ReadOnlyCredentialStore(resolved?.credentials),
    proxyController: proxyController,
    logger: _log,
  );

  _log(
    CampusLogLevel.info,
    'Ensuring campus SSO session (mode=${proxyController.mode.storageValue})...',
  );
  try {
    await api.ensureAuthenticated();
    await api.deepseek.ensureToken(forceRefresh: true);
    _log(
      CampusLogLevel.info,
      'DeepSeek token ready (webvpn_active=${proxyController.isWebVpnActive})',
    );
  } catch (e) {
    _log(
      CampusLogLevel.warning,
      'Startup auth/token probe failed ($e); server will still start and retry on requests.',
    );
  }

  final server = DeepSeekOpenAiProxyServer(
    gateway: api.deepseek,
    proxyController: proxyController,
    host: config.host,
    port: config.port,
    apiKey: config.apiKey,
    splitThinkTags: config.splitThinkTags,
    toolEmulationEnabled: config.toolEmulationEnabled,
    maxConcurrentRequests: config.maxConcurrency,
    maxQueryChars: config.maxQueryChars,
    maxSingleToolResultChars: config.maxSingleToolResultChars,
    maxEmptyRetries: config.maxEmptyRetries,
    maxContinuations: config.maxContinuations,
    conversationMode: config.conversationMode,
    logger: _log,
  );

  await server.start();
  stdout.writeln(
    'OpenAI-compatible proxy listening on http://${config.host}:${server.boundPort}/v1 '
    '(mode=${proxyController.mode.storageValue}, webvpn=${proxyController.isWebVpnActive}, '
    'conv=${config.conversationMode.name})',
  );

  final completer = Completer<void>();
  var shuttingDown = false;
  void shutdown(ProcessSignal sig) {
    if (shuttingDown) {
      exit(130);
    }
    shuttingDown = true;
    if (!completer.isCompleted) {
      _log(CampusLogLevel.info, 'Received $sig, shutting down...');
      completer.complete();
    }
  }

  final subscriptions = <StreamSubscription<ProcessSignal>>[
    ProcessSignal.sigint.watch().listen(shutdown),
    if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(shutdown),
  ];

  await completer.future;
  for (final sub in subscriptions) {
    await sub.cancel();
  }
  await server.close(force: true);
  api.sessionDio.dio.close(force: true);
  exit(0);
}
