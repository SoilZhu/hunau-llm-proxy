import 'dart:io';

import 'package:chilleast_core/chilleast_core.dart';

/// Desktop [CredentialStore] backed by the OS keyring (`secret-tool` on Linux,
/// `security` on macOS) with an in-memory cache so `CampusSessionManager` can
/// transparently re-authenticate when sessions expire.
class KeyringCredentialStore implements CredentialStore {
  KeyringCredentialStore({
    this.service = 'hunau-llm-proxy',
    this.account = 'default',
  });

  final String service;
  final String account;

  CampusCredentials? _cached;

  /// Currently cached credentials in memory (may be populated by [readCredentials]
  /// or [saveCredentials]).
  CampusCredentials? get cached => _cached;

  @override
  Future<CampusCredentials?> readCredentials() async {
    if (_cached != null && _cached!.isValid) {
      return _cached;
    }
    try {
      final user = await _lookup('username');
      final pass = await _lookup('password');
      if (user != null &&
          user.trim().isNotEmpty &&
          pass != null &&
          pass.isNotEmpty) {
        _cached = CampusCredentials(username: user.trim(), password: pass);
        return _cached;
      }
    } catch (_) {
      // Keyring unavailable or empty.
    }
    return null;
  }

  @override
  Future<void> saveCredentials(CampusCredentials credentials) async {
    _cached = credentials;
    if (!credentials.isValid) return;
    try {
      await _store('username', credentials.username, label: '$service username');
      await _store('password', credentials.password, label: '$service password');
    } catch (_) {
      // Keep in-memory cache even if OS keyring daemon is unavailable.
    }
  }

  @override
  Future<void> clearCredentials() async {
    _cached = null;
    try {
      await _delete('username');
      await _delete('password');
    } catch (_) {
      // Ignore if keyring entry doesn't exist.
    }
  }

  Future<String?> _lookup(String key) async {
    if (Platform.isLinux) {
      final res = await Process.run('secret-tool', [
        'lookup',
        'service',
        service,
        'key',
        key,
      ]);
      if (res.exitCode != 0) return null;
      final out = (res.stdout as String).trim();
      return out.isEmpty ? null : out;
    }
    if (Platform.isMacOS) {
      final res = await Process.run('security', [
        'find-generic-password',
        '-s',
        '$service.$key',
        '-a',
        account,
        '-w',
      ]);
      if (res.exitCode != 0) return null;
      final out = (res.stdout as String).trim();
      return out.isEmpty ? null : out;
    }
    return null;
  }

  Future<void> _store(String key, String value, {required String label}) async {
    if (Platform.isLinux) {
      final proc = await Process.start('secret-tool', [
        'store',
        '--label=$label',
        'service',
        service,
        'key',
        key,
      ]);
      proc.stdin.write(value);
      await proc.stdin.close();
      await proc.exitCode;
      return;
    }
    if (Platform.isMacOS) {
      await Process.run('security', [
        'add-generic-password',
        '-U',
        '-s',
        '$service.$key',
        '-a',
        account,
        '-w',
        value,
      ]);
    }
  }

  Future<void> _delete(String key) async {
    if (Platform.isLinux) {
      await Process.run('secret-tool', [
        'clear',
        'service',
        service,
        'key',
        key,
      ]);
      return;
    }
    if (Platform.isMacOS) {
      await Process.run('security', [
        'delete-generic-password',
        '-s',
        '$service.$key',
        '-a',
        account,
      ]);
    }
  }
}
