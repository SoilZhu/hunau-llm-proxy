import 'package:chilleast_core/chilleast_core.dart';
import 'package:hunau_llm_proxy/hunau_llm_proxy.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/proxy_controller.dart';
import 'src/proxy_settings.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const HunauLlmApp());
}

class HunauLlmApp extends StatelessWidget {
  const HunauLlmApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF3B82F6);
    return MaterialApp(
      title: 'HUNAU LLM 代理',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.light,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
      ),
      home: const ProxyDashboardPage(),
    );
  }
}

class ProxyDashboardPage extends StatefulWidget {
  const ProxyDashboardPage({super.key});

  @override
  State<ProxyDashboardPage> createState() => _ProxyDashboardPageState();
}

class _ProxyDashboardPageState extends State<ProxyDashboardPage> {
  final ProxyAppController _controller = ProxyAppController();

  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _portCtrl = TextEditingController();
  final _apiKeyCtrl = TextEditingController();
  final _maxConcCtrl = TextEditingController();
  final _maxRetryCtrl = TextEditingController();
  final _maxContCtrl = TextEditingController();
  final _maxQueryCtrl = TextEditingController();
  final _maxToolResCtrl = TextEditingController();
  final _logScrollCtrl = ScrollController();

  int _tab = 0;
  bool _showPassword = false;
  bool _showApiKey = false;
  bool _autoScrollLogs = true;
  bool _syncedControllers = false;
  int _lastLogCount = 0;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onControllerChanged);
    _controller.init();
  }

  void _onControllerChanged() {
    if (_controller.isInitialized && !_syncedControllers) {
      _syncedControllers = true;
      _syncInputsFromSettings(_controller.settings);
    }
    final count = _controller.logs.length;
    if (_autoScrollLogs && count != _lastLogCount) {
      _lastLogCount = count;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_logScrollCtrl.hasClients) {
          _logScrollCtrl.jumpTo(_logScrollCtrl.position.maxScrollExtent);
        }
      });
    }
    if (mounted) setState(() {});
  }

  void _syncInputsFromSettings(ProxySettings s) {
    _userCtrl.text = s.username;
    final savedPass = _controller.savedPassword;
    if (savedPass != null && savedPass.isNotEmpty) {
      _passCtrl.text = savedPass;
    }
    _portCtrl.text = s.port.toString();
    _apiKeyCtrl.text = s.apiKey;
    _maxConcCtrl.text = s.maxConcurrency.toString();
    _maxRetryCtrl.text = s.maxEmptyRetries.toString();
    _maxContCtrl.text = s.maxContinuations.toString();
    _maxQueryCtrl.text = s.maxQueryChars.toString();
    _maxToolResCtrl.text = s.maxSingleToolResultChars.toString();
  }

  ProxySettings _collectSettings() {
    final s = _controller.settings;
    int parseInt(TextEditingController c, int fallback, int min, int max) =>
        (int.tryParse(c.text.trim()) ?? fallback).clamp(min, max);

    return s.copyWith(
      username: _userCtrl.text.trim(),
      port: parseInt(_portCtrl, s.port, 1, 65535),
      apiKey: _apiKeyCtrl.text.trim(),
      maxConcurrency: parseInt(_maxConcCtrl, s.maxConcurrency, 1, 32),
      maxEmptyRetries: parseInt(_maxRetryCtrl, s.maxEmptyRetries, 0, 10),
      maxContinuations: parseInt(_maxContCtrl, s.maxContinuations, 0, 10),
      maxQueryChars: parseInt(_maxQueryCtrl, s.maxQueryChars, 2000, 65000),
      maxSingleToolResultChars:
          parseInt(_maxToolResCtrl, s.maxSingleToolResultChars, 500, 50000),
    );
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          width: 320,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  Future<void> _saveCurrentSettings() async {
    await _controller.updateSettings(_collectSettings());
    _toast(_controller.isRunning ? '已保存（重启服务生效）' : '已保存');
  }

  Future<void> _toggleServer() async {
    if (_controller.isRunning) {
      await _controller.stopProxy();
    } else {
      await _controller.updateSettings(_collectSettings());
      await _controller.startProxy(password: _passCtrl.text);
    }
  }

  void _copy(String text, String label) {
    Clipboard.setData(ClipboardData(text: text));
    _toast('已复制 $label');
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _controller.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    _portCtrl.dispose();
    _apiKeyCtrl.dispose();
    _maxConcCtrl.dispose();
    _maxRetryCtrl.dispose();
    _maxContCtrl.dispose();
    _maxQueryCtrl.dispose();
    _maxToolResCtrl.dispose();
    _logScrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final running = _controller.isRunning;
    final busy = _controller.isBusy;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Row(
          children: [
            Icon(
              Icons.circle,
              size: 10,
              color: running ? Colors.green : cs.outline,
            ),
            const SizedBox(width: 10),
            const Text('HUNAU LLM 代理'),
            const SizedBox(width: 10),
            if (running)
              Chip(
                label: Text(
                  _controller.isWebVpnActive ? 'WebVPN' : '直连',
                  style: const TextStyle(fontSize: 12),
                ),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
              ),
          ],
        ),
        actions: [
          if (running)
            TextButton.icon(
              onPressed: _controller.isBusyPing ? null : _controller.pingProxy,
              icon: _controller.isBusyPing
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.network_ping, size: 18),
              label: const Text('测通'),
            ),
          const SizedBox(width: 6),
          FilledButton.icon(
            onPressed: busy ? null : _toggleServer,
            style: running
                ? FilledButton.styleFrom(
                    backgroundColor: cs.error,
                    foregroundColor: cs.onError,
                  )
                : null,
            icon: busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(running ? Icons.stop_rounded : Icons.play_arrow_rounded),
            label: Text(running ? '停止' : '启动'),
          ),
          const SizedBox(width: 16),
        ],
      ),
      body: !_controller.isInitialized
          ? const Center(child: CircularProgressIndicator())
          : Row(
              children: [
                NavigationRail(
                  selectedIndex: _tab,
                  onDestinationSelected: (i) => setState(() => _tab = i),
                  labelType: NavigationRailLabelType.all,
                  destinations: const [
                    NavigationRailDestination(
                      icon: Icon(Icons.dashboard_outlined),
                      selectedIcon: Icon(Icons.dashboard),
                      label: Text('总览'),
                    ),
                    NavigationRailDestination(
                      icon: Icon(Icons.person_outline),
                      selectedIcon: Icon(Icons.person),
                      label: Text('账号'),
                    ),
                    NavigationRailDestination(
                      icon: Icon(Icons.tune_outlined),
                      selectedIcon: Icon(Icons.tune),
                      label: Text('高级'),
                    ),
                  ],
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: switch (_tab) {
                    0 => _buildOverview(context),
                    1 => _buildAccount(context),
                    _ => _buildAdvanced(context),
                  },
                ),
              ],
            ),
    );
  }

  Widget _buildOverview(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = _controller.settings;
    final baseUrl = _controller.localBaseUrl;
    final apiKeyHint = s.effectiveApiKey ?? 'sk-local';

    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_controller.lastError != null) ...[
            Card(
              color: cs.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  _controller.lastError!,
                  style: TextStyle(color: cs.onErrorContainer, fontSize: 13),
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
          Row(
            children: [
              _StatCard('端口', '${_controller.boundPort}'),
              const SizedBox(width: 10),
              _StatCard('绑定', s.shareLan ? '0.0.0.0' : '127.0.0.1'),
              const SizedBox(width: 10),
              _StatCard(
                '活跃 / 排队',
                '${_controller.activeRequests} / ${_controller.queuedRequests}',
              ),
              const SizedBox(width: 10),
              _StatCard('复用会话', '${_controller.cachedConversations}'),
              const SizedBox(width: 10),
              const _StatCard('窗口 / 输出', '30K / 4K'),
            ],
          ),
          const SizedBox(height: 12),
          Card.outlined(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _CopyRow(
                    label: 'Base URL',
                    value: baseUrl,
                    onCopy: () => _copy(baseUrl, 'Base URL'),
                  ),
                  if (s.shareLan && _controller.lanBaseUrls.isNotEmpty)
                    for (final url in _controller.lanBaseUrls)
                      _CopyRow(
                        label: '局域网',
                        value: url,
                        onCopy: () => _copy(url, '局域网地址'),
                      ),
                  _CopyRow(
                    label: '模型',
                    value: 'hunau-llm',
                    onCopy: () => _copy('hunau-llm', '模型 ID'),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: () => _copy(
                          'curl $baseUrl/chat/completions '
                          '-H "Content-Type: application/json" '
                          '-H "Authorization: Bearer $apiKeyHint" '
                          '-d \'{"model":"hunau-llm","messages":[{"role":"user","content":"你好"}]}\'',
                          'curl',
                        ),
                        icon: const Icon(Icons.terminal, size: 16),
                        label: const Text('复制 curl'),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () => _copy(
                          'from openai import OpenAI\n'
                          'client = OpenAI(base_url="$baseUrl", api_key="$apiKeyHint")\n'
                          'resp = client.chat.completions.create(model="hunau-llm", messages=[{"role":"user","content":"你好"}])\n'
                          'print(resp.choices[0].message.content)',
                          'Python 代码',
                        ),
                        icon: const Icon(Icons.code, size: 16),
                        label: const Text('复制 Python'),
                      ),
                      if (_controller.lastPingSummary != null) ...[
                        const SizedBox(width: 14),
                        Expanded(
                          child: Text(
                            _controller.lastPingSummary!,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Card.outlined(
              margin: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                    child: Row(
                      children: [
                        Text(
                          '日志 (${_controller.logs.length})',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const Spacer(),
                        Row(
                          children: [
                            const Text('自动滚动', style: TextStyle(fontSize: 12)),
                            Checkbox(
                              value: _autoScrollLogs,
                              onChanged: (v) =>
                                  setState(() => _autoScrollLogs = v ?? true),
                            ),
                          ],
                        ),
                        TextButton(
                          onPressed: _controller.clearLogs,
                          child: const Text('清空'),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: _controller.logs.isEmpty
                        ? const Center(child: Text('暂无日志'))
                        : SelectionArea(
                            child: ListView.builder(
                              controller: _logScrollCtrl,
                              padding: const EdgeInsets.all(12),
                              itemCount: _controller.logs.length,
                              itemBuilder: (context, index) {
                                final e = _controller.logs[index];
                                final color = switch (e.level) {
                                  CampusLogLevel.error => cs.error,
                                  CampusLogLevel.warning => Colors.amber.shade700,
                                  CampusLogLevel.info => cs.onSurface,
                                  CampusLogLevel.debug => cs.outline,
                                };
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 2.5),
                                  child: Text(
                                    '[${e.formattedTime}] [${e.level.name.toUpperCase()}] ${e.message}',
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 12,
                                      color: color,
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAccount(BuildContext context) {
    final s = _controller.settings;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Card.outlined(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('账号', style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _userCtrl,
                      decoration: const InputDecoration(
                        labelText: '学号',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _passCtrl,
                      obscureText: !_showPassword,
                      decoration: InputDecoration(
                        labelText: '密码',
                        isDense: true,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(
                            _showPassword
                                ? Icons.visibility_off
                                : Icons.visibility,
                            size: 18,
                          ),
                          onPressed: () =>
                              setState(() => _showPassword = !_showPassword),
                        ),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('记住密码'),
                      value: s.rememberPassword,
                      onChanged: (v) => _controller.updateSettings(
                        _collectSettings().copyWith(rememberPassword: v),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('自动登录'),
                      value: s.autoLogin,
                      onChanged: (v) => _controller.updateSettings(
                        _collectSettings().copyWith(autoLogin: v),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          onPressed: _controller.isBusy
                              ? null
                              : () => _controller.login(
                                    username: _userCtrl.text,
                                    password: _passCtrl.text,
                                  ),
                          icon: const Icon(Icons.login, size: 18),
                          label: const Text('登录'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _controller.reprobeDirectRoute,
                          icon: const Icon(Icons.refresh, size: 18),
                          label: const Text('重探直连'),
                        ),
                        TextButton.icon(
                          onPressed: _controller.isBusy
                              ? null
                              : _controller.clearSession,
                          icon: const Icon(Icons.logout, size: 18),
                          label: const Text('清空会话'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card.outlined(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('网络与鉴权', style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: SegmentedButton<CampusProxyMode>(
                            segments: const [
                              ButtonSegment(
                                value: CampusProxyMode.auto,
                                label: Text('自动'),
                              ),
                              ButtonSegment(
                                value: CampusProxyMode.direct,
                                label: Text('直连'),
                              ),
                              ButtonSegment(
                                value: CampusProxyMode.webvpn,
                                label: Text('WebVPN'),
                              ),
                            ],
                            selected: {s.proxyMode},
                            onSelectionChanged: (set) =>
                                _controller.updateSettings(
                              _collectSettings().copyWith(proxyMode: set.first),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        SizedBox(
                          width: 96,
                          child: TextField(
                            controller: _portCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: '端口',
                              isDense: true,
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        s.shareLan ? '局域网共享 (0.0.0.0)' : '仅本机 (127.0.0.1)',
                      ),
                      value: s.shareLan,
                      onChanged: (v) async {
                        await _controller.updateSettings(
                          _collectSettings().copyWith(shareLan: v),
                        );
                        if (v) await _controller.refreshLanAddresses();
                      },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启用 API Key'),
                      value: s.authEnabled,
                      onChanged: (v) {
                        var key = _apiKeyCtrl.text.trim();
                        if (v && key.isEmpty) {
                          key = _controller.generateRandomApiKey();
                          _apiKeyCtrl.text = key;
                        }
                        _controller.updateSettings(
                          _collectSettings()
                              .copyWith(authEnabled: v, apiKey: key),
                        );
                      },
                    ),
                    if (s.authEnabled) ...[
                      const SizedBox(height: 6),
                      TextField(
                        controller: _apiKeyCtrl,
                        obscureText: !_showApiKey,
                        decoration: InputDecoration(
                          labelText: 'API Key',
                          isDense: true,
                          border: const OutlineInputBorder(),
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: Icon(
                                  _showApiKey
                                      ? Icons.visibility_off
                                      : Icons.visibility,
                                  size: 18,
                                ),
                                onPressed: () =>
                                    setState(() => _showApiKey = !_showApiKey),
                              ),
                              IconButton(
                                icon: const Icon(Icons.casino_outlined, size: 18),
                                onPressed: () {
                                  final key = _controller.generateRandomApiKey();
                                  _apiKeyCtrl.text = key;
                                  _controller.updateSettings(
                                    _collectSettings().copyWith(apiKey: key),
                                  );
                                },
                              ),
                              IconButton(
                                icon: const Icon(Icons.copy, size: 18),
                                onPressed: () =>
                                    _copy(_apiKeyCtrl.text.trim(), 'API Key'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _saveCurrentSettings,
                icon: const Icon(Icons.save_outlined, size: 18),
                label: const Text('保存'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAdvanced(BuildContext context) {
    final s = _controller.settings;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Card.outlined(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('协议', style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: SegmentedButton<ConversationMode>(
                            segments: const [
                              ButtonSegment(
                                value: ConversationMode.reuse,
                                label: Text('复用'),
                              ),
                              ButtonSegment(
                                value: ConversationMode.stateless,
                                label: Text('无状态'),
                              ),
                            ],
                            selected: {s.conversationMode},
                            onSelectionChanged: (set) =>
                                _controller.updateSettings(
                              _collectSettings()
                                  .copyWith(conversationMode: set.first),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: _controller.clearConversationCache,
                          child: const Text('清缓存'),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Tool Calling'),
                      value: s.toolEmulation,
                      onChanged: (v) => _controller.updateSettings(
                        _collectSettings().copyWith(toolEmulation: v),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('拆分 <think>'),
                      value: s.splitThinkTags,
                      onChanged: (v) => _controller.updateSettings(
                        _collectSettings().copyWith(splitThinkTags: v),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card.outlined(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('限制', style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(child: _numField(_maxConcCtrl, '并发上限')),
                        const SizedBox(width: 8),
                        Expanded(child: _numField(_maxRetryCtrl, '空流重试')),
                        const SizedBox(width: 8),
                        Expanded(child: _numField(_maxContCtrl, '截断续写')),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(child: _numField(_maxQueryCtrl, '字符预算')),
                        const SizedBox(width: 8),
                        Expanded(child: _numField(_maxToolResCtrl, '工具截断')),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _saveCurrentSettings,
                icon: const Icon(Icons.save_outlined, size: 18),
                label: const Text('保存'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _numField(TextEditingController ctrl, String label) {
    return TextField(
      controller: ctrl,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Card.outlined(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 4),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CopyRow extends StatelessWidget {
  const _CopyRow({
    required this.label,
    required this.value,
    required this.onCopy,
  });

  final String label;
  final String value;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          SizedBox(
            width: 84,
            child: Text(label, style: Theme.of(context).textTheme.bodySmall),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
            ),
          ),
          IconButton(
            tooltip: '复制',
            icon: const Icon(Icons.copy, size: 16),
            onPressed: onCopy,
          ),
        ],
      ),
    );
  }
}
