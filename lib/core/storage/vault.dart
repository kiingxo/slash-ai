import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Key/value storage for secrets: API keys, tokens, SSH credentials.
///
/// Everything else (preferences, history, cached JSON) lives in `Prefs`.
abstract interface class Vault {
  Future<String?> read(String key);

  /// Writes [value]; a null or blank value deletes the key.
  Future<void> write(String key, String? value);

  Future<void> delete(String key);

  Future<void> wipe();
}

/// Platform keychain / keystore backed vault.
class SecureVault implements Vault {
  SecureVault([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) async {
    final value = await _storage.read(key: key);
    return (value == null || value.isEmpty) ? null : value;
  }

  @override
  Future<void> write(String key, String? value) async {
    if (value == null || value.trim().isEmpty) {
      await _storage.delete(key: key);
    } else {
      await _storage.write(key: key, value: value.trim());
    }
  }

  @override
  Future<void> delete(String key) => _storage.delete(key: key);

  @override
  Future<void> wipe() => _storage.deleteAll();
}

/// In-memory vault for tests and previews.
class MemoryVault implements Vault {
  final Map<String, String> data = {};

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String? value) async {
    if (value == null || value.trim().isEmpty) {
      data.remove(key);
    } else {
      data[key] = value.trim();
    }
  }

  @override
  Future<void> delete(String key) async => data.remove(key);

  @override
  Future<void> wipe() async => data.clear();
}

abstract final class VaultKeys {
  static const githubToken = 'github.token';
  static String providerKey(String providerId) => 'ai.$providerId.key';
  static String serverSecret(String serverId) => 'ops.server.$serverId.secret';
  static String serverPassphrase(String serverId) =>
      'ops.server.$serverId.passphrase';
}

final vaultProvider = Provider<Vault>((ref) => SecureVault());
