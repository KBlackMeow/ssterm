import '../models/mcp_server_config.dart';
import 'api_key_storage.dart';

/// Persists sensitive MCP HTTP headers and stdio env variables in
/// [ApiKeyStorage] rather than plaintext config JSON.
class McpSecretStorage {
  McpSecretStorage._();

  static String headerKeyId(String serverId, String headerName) =>
      'mcp.$serverId.header.$headerName';

  static String envKeyId(String serverId, String envName) =>
      'mcp.$serverId.env.$envName';

  /// Stores all real (non-placeholder) sensitive header/env values for
  /// [config] in [ApiKeyStorage].
  static Future<void> storeSecretsFor(McpServerConfig config) async {
    final headers = config.headers;
    if (headers != null) {
      for (final entry in headers.entries) {
        if (McpServerConfig.isSensitiveKey(entry.key) &&
            entry.value.isNotEmpty &&
            entry.value != McpServerConfig.secretPlaceholder) {
          await ApiKeyStorage.store(
            headerKeyId(config.id, entry.key),
            entry.value,
          );
        }
      }
    }
    final env = config.env;
    if (env != null) {
      for (final entry in env.entries) {
        if (McpServerConfig.isSensitiveKey(entry.key) &&
            entry.value.isNotEmpty &&
            entry.value != McpServerConfig.secretPlaceholder) {
          await ApiKeyStorage.store(
            envKeyId(config.id, entry.key),
            entry.value,
          );
        }
      }
    }
  }

  /// Resolves placeholder values from [ApiKeyStorage] and automatically
  /// migrates any legacy plaintext secrets found on [config] into
  /// [ApiKeyStorage]. Returns a copy ready for runtime transport connection.
  static Future<McpServerConfig> resolveSecretsFor(
    McpServerConfig config,
  ) async {
    Map<String, String>? resolvedHeaders;
    if (config.headers != null) {
      resolvedHeaders = <String, String>{};
      for (final entry in config.headers!.entries) {
        if (!McpServerConfig.isSensitiveKey(entry.key)) {
          resolvedHeaders[entry.key] = entry.value;
          continue;
        }
        final keyId = headerKeyId(config.id, entry.key);
        if (entry.value == McpServerConfig.secretPlaceholder) {
          final loaded = await ApiKeyStorage.load(keyId);
          if (loaded != null && loaded.isNotEmpty) {
            resolvedHeaders[entry.key] = loaded;
          }
        } else {
          if (entry.value.isNotEmpty) {
            await ApiKeyStorage.store(keyId, entry.value);
          }
          resolvedHeaders[entry.key] = entry.value;
        }
      }
    }

    Map<String, String>? resolvedEnv;
    if (config.env != null) {
      resolvedEnv = <String, String>{};
      for (final entry in config.env!.entries) {
        if (!McpServerConfig.isSensitiveKey(entry.key)) {
          resolvedEnv[entry.key] = entry.value;
          continue;
        }
        final keyId = envKeyId(config.id, entry.key);
        if (entry.value == McpServerConfig.secretPlaceholder) {
          final loaded = await ApiKeyStorage.load(keyId);
          if (loaded != null && loaded.isNotEmpty) {
            resolvedEnv[entry.key] = loaded;
          }
        } else {
          if (entry.value.isNotEmpty) {
            await ApiKeyStorage.store(keyId, entry.value);
          }
          resolvedEnv[entry.key] = entry.value;
        }
      }
    }

    return config.copyWith(
      headers: resolvedHeaders,
      env: resolvedEnv,
    );
  }

  /// Deletes any stored secrets belonging to [config].
  static Future<void> deleteSecretsFor(McpServerConfig config) async {
    final headers = config.headers;
    if (headers != null) {
      for (final key in headers.keys) {
        if (McpServerConfig.isSensitiveKey(key)) {
          await ApiKeyStorage.delete(headerKeyId(config.id, key));
        }
      }
    }
    final env = config.env;
    if (env != null) {
      for (final key in env.keys) {
        if (McpServerConfig.isSensitiveKey(key)) {
          await ApiKeyStorage.delete(envKeyId(config.id, key));
        }
      }
    }
  }
}
