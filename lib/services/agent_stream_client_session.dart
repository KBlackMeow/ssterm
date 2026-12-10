import 'dart:io';
import 'dart:math' show Random;

import 'secret_redactor.dart';

/// Agent 流结束或取消时调用的 HTTP 客户端关闭函数。`force`
/// 用于要求中断仍在进行的网络请求。
typedef AgentHttpClientCloser =
    void Function(HttpClient client, {required bool force});

/// Conversation id attached to each pooled [HttpClient], read by provider
/// request builders to set gateway routing headers (e.g. `x-opencode-session`).
final Expando<String> agentClientSessionIds = Expando<String>();

/// Owns the reusable HTTP connection pool for one agent-loop invocation.
class AgentStreamClientSession {
  AgentStreamClientSession({
    HttpClient Function()? clientFactory,
    AgentHttpClientCloser? clientCloser,
    this.conversationId,
  }) : _clientFactory = clientFactory ?? _defaultClientFactory,
       _clientCloser = clientCloser ?? _closeClient;

  static HttpClient _defaultClientFactory() {
    final client = HttpClient();
    // Guard timeout setters for lightweight test HttpClient stubs that only
    // override request methods via HttpOverrides.
    try {
      client.connectionTimeout = const Duration(seconds: 30);
      client.idleTimeout = const Duration(seconds: 90);
    } on UnimplementedError {
      // Ignore on minimal test doubles.
    }
    return client;
  }

  final HttpClient Function() _clientFactory;
  final AgentHttpClientCloser _clientCloser;

  /// Stable id of the conversation this session serves (cache-affinity key).
  final String? conversationId;

  HttpClient? _client;
  bool _closed = false;

  HttpClient get client {
    if (_closed) {
      throw StateError('Agent stream client session is closed.');
    }
    final client = _client ??= _clientFactory();
    if (conversationId != null) agentClientSessionIds[client] = conversationId;
    return client;
  }

  /// Discards a potentially unhealthy pool while keeping this session usable.
  void reset() {
    if (_closed) return;
    final client = _client;
    _client = null;
    if (client != null) {
      _clientCloser(client, force: true);
    }
  }

  /// Resets only when [expected] still owns this session's active pool.
  void resetIfCurrent(HttpClient expected) {
    if (!identical(_client, expected)) return;
    reset();
  }

  /// Permanently closes this task-scoped session.
  void close({bool force = false}) {
    if (_closed) return;
    _closed = true;
    final client = _client;
    _client = null;
    if (client != null) {
      _clientCloser(client, force: force);
    }
  }

  static void _closeClient(HttpClient client, {required bool force}) {
    client.close(force: force);
  }
}

/// 流式请求遇到限流或瞬时网络错误时使用的重试时序。不同错误类别采用不同延迟；
/// 永久错误应直接返回，不进入重试。
class AgentStreamRetryPolicy {
  static const maxRateLimitRetries = 5;
  static const maxRetryAfter = Duration(seconds: 30);

  static const _rateLimitDelays = [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
  ];

  static const _serverErrorDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
  ];

  static const _delays = [
    Duration(milliseconds: 500),
    Duration(milliseconds: 1500),
    Duration(milliseconds: 3500),
  ];

  static Duration? delayAfterAttempt(
    int attempt, {
    bool isRateLimited = false,
    bool isServerError = false,
    Duration? retryAfter,
  }) {
    if (isRateLimited) {
      if (attempt < 1 || attempt > maxRateLimitRetries) return null;
      if (retryAfter != null && retryAfter > Duration.zero) {
        return retryAfter > maxRetryAfter ? maxRetryAfter : retryAfter;
      }
      return _rateLimitDelays[attempt - 1];
    }
    if (isServerError) {
      final index = attempt - 1;
      if (index < 0 || index >= _serverErrorDelays.length) return null;
      if (retryAfter != null && retryAfter > Duration.zero) {
        return retryAfter > maxRetryAfter ? maxRetryAfter : retryAfter;
      }
      return _serverErrorDelays[index];
    }
    final index = attempt - 1;
    if (index < 0 || index >= _delays.length) return null;
    return _delays[index];
  }

  /// Applies bounded +/-20% jitter so concurrent tabs do not thunder-herd.
  static Duration withJitter(Duration base, [Random? random]) {
    if (base <= Duration.zero) return Duration.zero;
    final rng = random ?? Random();
    final factor = 0.8 + rng.nextDouble() * 0.4;
    return Duration(milliseconds: (base.inMilliseconds * factor).round());
  }

  static bool canRetry({
    required int attempt,
    required bool hasText,
    required bool hasReasoning,
    required bool hasToolCalls,
    required bool isActive,
    required bool isTransient,
    bool isRateLimited = false,
    bool isServerError = false,
    Duration? retryAfter,
  }) {
    return delayAfterAttempt(
              attempt,
              isRateLimited: isRateLimited,
              isServerError: isServerError,
              retryAfter: retryAfter,
            ) !=
            null &&
        !hasText &&
        !hasReasoning &&
        !hasToolCalls &&
        isActive &&
        (isTransient || isRateLimited || isServerError);
  }
}

/// 在写日志前遮蔽 URL 凭据等敏感值并裁剪过长内容，
/// 避免诊断日志泄露密钥或被异常响应撑大。
class AgentStreamLogSanitizer {
  static final _uriUserInfo = RegExp(r'(https?://)[^/@\s]+@');
  static final _sensitiveValue = RegExp(
    r'((?:[?&]|\b)(?:key|api[_-]?key|token|access[_-]?token|authorization)=)[^&\s,]+',
    caseSensitive: false,
  );

  static String message(Object error) {
    final base = '$error'
        .replaceAllMapped(
          _uriUserInfo,
          (match) => '${match.group(1)}[REDACTED]@',
        )
        .replaceAllMapped(
          _sensitiveValue,
          (match) => '${match.group(1)}[REDACTED]',
        );
    return SecretRedactor.redact(base);
  }
}
