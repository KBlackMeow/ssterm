import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../utils/app_dir.dart';
import 'credential_crypto.dart';

/// Injectable OS-keychain interface so [ApiKeyStorage] can be tested
/// deterministically without touching the host keychain.
abstract interface class KeychainStore {
  Future<void> write({required String key, required String value});
  Future<String?> read({required String key});
  Future<void> delete({required String key});
}

class _FlutterSecureKeychainStore implements KeychainStore {
  final _storage = const FlutterSecureStorage();

  @override
  Future<void> write({required String key, required String value}) =>
      _storage.write(key: key, value: value);

  @override
  Future<String?> read({required String key}) => _storage.read(key: key);

  @override
  Future<void> delete({required String key}) => _storage.delete(key: key);
}

/// API key storage backed primarily by the OS keychain.
///
/// When the OS keychain succeeds, secrets never touch disk. Only when the OS
/// keychain is unavailable (e.g., unsigned macOS debug builds or headless
/// Linux without a keyring) does storage fall back to an encrypted,
/// `0600`-permissioned file at `~/.ssterm/api_keys.enc`.
///
/// Any legacy plaintext `~/.ssterm/api_keys.json` is automatically migrated
/// into the keychain (or encrypted fallback) and deleted on access.
class ApiKeyStorage {
  static KeychainStore _keychain = _FlutterSecureKeychainStore();
  static Directory? _dataDirOverride;
  static const _prefix = 'ssterm.api.';
  static Map<String, String>? _fallbackCache;
  static bool _legacyMigrationChecked = false;

  /// Test hook to inject a fake keychain and isolated storage directory.
  static void configureForTest({
    KeychainStore? keychain,
    Directory? dataDir,
  }) {
    _keychain = keychain ?? _FlutterSecureKeychainStore();
    _dataDirOverride = dataDir;
    _fallbackCache = null;
    _legacyMigrationChecked = false;
  }

  /// Restores production defaults after a unit test.
  static void resetForTest() => configureForTest();

  static Future<Directory> _dataDir() async {
    final override = _dataDirOverride;
    if (override != null) {
      if (!await override.exists()) await override.create(recursive: true);
      return override;
    }
    final dir = await appDataDir();
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['700', dir.path]);
      } catch (_) {}
    }
    return dir;
  }

  static Future<File> get _encryptedFile async =>
      File('${(await _dataDir()).path}/api_keys.enc');

  static Future<File> get _legacyPlaintextFile async =>
      File('${(await _dataDir()).path}/api_keys.json');

  static Future<void> _loadFallbackCache() async {
    if (_fallbackCache != null) return;
    final map = <String, String>{};

    // Load encrypted fallback file if present.
    try {
      final enc = await _encryptedFile;
      if (await enc.exists()) {
        final raw = await enc.readAsString();
        final decrypted = await CredentialCrypto.decrypt(raw.trim());
        if (decrypted != null) {
          final decoded = jsonDecode(decrypted);
          if (decoded is Map) {
            for (final entry in decoded.entries) {
              if (entry.key is String && entry.value is String) {
                map[entry.key as String] = entry.value as String;
              }
            }
          }
        }
      }
    } catch (_) {}

    _fallbackCache = map;
    await _migrateLegacyPlaintextIfPresent();
  }

  static Future<void> _migrateLegacyPlaintextIfPresent() async {
    if (_legacyMigrationChecked) return;
    _legacyMigrationChecked = true;
    try {
      final legacy = await _legacyPlaintextFile;
      if (!await legacy.exists()) return;
      final raw = await legacy.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        await _deleteIfExists(legacy);
        return;
      }
      final fallback = _fallbackCache ?? <String, String>{};
      var fallbackDirty = false;
      for (final entry in decoded.entries) {
        final id = entry.key;
        final val = entry.value;
        if (id is! String || val is! String || val.isEmpty) continue;
        var storedInKeychain = false;
        try {
          await _keychain.write(key: '$_prefix$id', value: val);
          storedInKeychain = true;
        } catch (_) {
          storedInKeychain = false;
        }
        if (storedInKeychain) {
          if (fallback.remove(id) != null) fallbackDirty = true;
        } else {
          fallback[id] = val;
          fallbackDirty = true;
        }
      }
      _fallbackCache = fallback;
      if (fallbackDirty) {
        await _persistEncryptedFallback();
      }
      await _deleteIfExists(legacy);
    } catch (_) {
      // Never crash startup on a malformed legacy file.
    }
  }

  static Future<void> _persistEncryptedFallback() async {
    final cache = _fallbackCache;
    if (cache == null) return;
    try {
      final f = await _encryptedFile;
      if (cache.isEmpty) {
        await _deleteIfExists(f);
        return;
      }
      if (!Platform.isWindows) {
        if (!await f.exists()) {
          await f.create(recursive: true);
        }
        try {
          await Process.run('chmod', ['600', f.path]);
        } catch (_) {}
      }
      final encrypted = await CredentialCrypto.encrypt(jsonEncode(cache));
      await f.writeAsString(encrypted, flush: true);
      if (!Platform.isWindows) {
        try {
          await Process.run('chmod', ['600', f.path]);
        } catch (_) {}
      }
    } catch (_) {}
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static Future<void> store(String providerId, String key) async {
    var storedInKeychain = false;
    try {
      await _keychain.write(key: '$_prefix$providerId', value: key);
      storedInKeychain = true;
    } catch (_) {
      storedInKeychain = false;
    }

    await _loadFallbackCache();
    if (storedInKeychain) {
      // Keychain succeeded: remove any disk fallback copy so plaintext or
      // stale fallback copies do not linger on disk.
      if (_fallbackCache!.remove(providerId) != null) {
        await _persistEncryptedFallback();
      }
    } else {
      _fallbackCache![providerId] = key;
      await _persistEncryptedFallback();
    }
  }

  static Future<String?> load(String providerId) async {
    // Trigger one-time migration of any legacy plaintext file.
    await _migrateLegacyPlaintextIfPresent();
    try {
      final v = await _keychain.read(key: '$_prefix$providerId');
      if (v != null) return v;
    } catch (_) {}
    await _loadFallbackCache();
    return _fallbackCache![providerId];
  }

  static Future<void> delete(String providerId) async {
    try {
      await _keychain.delete(key: '$_prefix$providerId');
    } catch (_) {}
    await _loadFallbackCache();
    if (_fallbackCache!.remove(providerId) != null) {
      await _persistEncryptedFallback();
    }
  }
}
