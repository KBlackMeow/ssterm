import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../utils/app_dir.dart';
import 'agent_session_store.dart';

/// 会话注册表对外暴露的会话描述，不包含运行中的客户端或互斥锁等内部资源。
/// 可用于列出会话和选择恢复目标。
class AgentSessionDescriptor {
  const AgentSessionDescriptor({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;

  AgentSessionDescriptor copyWith({String? title, DateTime? updatedAt}) =>
      AgentSessionDescriptor(
        id: id,
        title: title ?? this.title,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, String> toJson() => {
    'id': id,
    'title': title,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  factory AgentSessionDescriptor.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid agent session');
    final id = raw['id'];
    final title = raw['title'];
    final createdAt = raw['createdAt'];
    final updatedAt = raw['updatedAt'];
    if (id is! String ||
        title is! String ||
        createdAt is! String ||
        updatedAt is! String) {
      throw const FormatException('Invalid agent session');
    }
    final created = DateTime.tryParse(createdAt);
    final updated = DateTime.tryParse(updatedAt);
    if (created == null || updated == null) {
      throw const FormatException('Invalid agent session time');
    }
    return AgentSessionDescriptor(
      id: id,
      title: title,
      createdAt: created.toUtc(),
      updatedAt: updated.toUtc(),
    );
  }
}

/// 会话不存在、已关闭或无法取得访问权时抛出。调用方可将其作为会话级错误处理，
/// 而不应继续使用失效的 lease。
class AgentSessionUnavailableException implements Exception {
  const AgentSessionUnavailableException(this.sessionId);
  final String sessionId;

  @override
  String toString() => 'Agent session is unavailable: $sessionId';
}

/// 对注册会话的临时独占租约。使用者必须在操作结束后释放租约，
/// 否则其他请求可能无法取得该会话。
class AgentSessionLease {
  AgentSessionLease._(this._registry, this.session, this._token);

  final AgentSessionRegistry _registry;
  final AgentSessionDescriptor session;
  final String _token;
  var _released = false;

  Future<void> release() async {
    if (_released) return;
    _released = true;
    _registry._release(session.id, _token);
  }
}

/// 带占用状态的会话摘要，供历史列表和跨会话只读检索使用。
class AgentSessionSummary {
  const AgentSessionSummary({required this.session, required this.inUse});

  final AgentSessionDescriptor session;
  final bool inUse;
}

/// 跨会话全文搜索的命中条目。
class AgentSessionSearchHit {
  const AgentSessionSearchHit({
    required this.session,
    required this.inUse,
    required this.source,
    required this.snippet,
  });

  final AgentSessionDescriptor session;
  final bool inUse;
  final String source;
  final String snippet;
}

/// 为标签和后台任务登记 Agent 会话，提供查找、占用和释放机制，
/// 避免同一会话被并发执行路径同时修改。
class AgentSessionRegistry {
  AgentSessionRegistry({this.indexFile});

  static const _schemaVersion = 1;
  static final _validSessionIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,80}$');
  static final Map<String, Map<String, String>> _leasesByIndex = {};
  final File? indexFile;

  static bool isValidSessionId(String id) => _validSessionIdPattern.hasMatch(id);

  /// Resolves the snapshot file adjacent to this registry's index file so
  /// both production `appDataDir()` and isolated test directories share one root.
  Future<File> snapshotFile(String sessionId) async {
    if (!isValidSessionId(sessionId)) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid session id');
    }
    final index = await _index();
    return File('${index.parent.path}/$sessionId.json');
  }

  /// Generates an opaque session id synchronously so callers can start
  /// buffering a first user turn before registry I/O completes.
  String newSessionId() => _newId();

  Future<AgentSessionLease> createAndAcquire({
    String? sessionId,
    String title = 'New session',
  }) async {
    final sessions = await _read();
    final now = DateTime.now().toUtc();
    final session = AgentSessionDescriptor(
      id: sessionId ?? _newId(),
      title: title,
      createdAt: now,
      updatedAt: now,
    );
    sessions.add(session);
    await _write(sessions);
    return _acquire(session);
  }

  Future<List<AgentSessionDescriptor>> listAvailable() async {
    final sessions = await _read();
    final leases = _leasesFor(await _index());
    return sessions.where((session) => !leases.containsKey(session.id)).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  /// Lists all sessions (including those currently leased by other tabs) sorted
  /// by most recently updated, optionally excluding [excludeSessionId] and
  /// filtering by title [query].
  Future<List<AgentSessionSummary>> listAll({
    String? excludeSessionId,
    String? query,
    int? limit,
  }) async {
    final sessions = await _read();
    final leases = _leasesFor(await _index());
    final needle = query?.trim().toLowerCase() ?? '';
    final result = <AgentSessionSummary>[
      for (final session in sessions)
        if (session.id != excludeSessionId &&
            (needle.isEmpty || session.title.toLowerCase().contains(needle)))
          AgentSessionSummary(
            session: session,
            inUse: leases.containsKey(session.id),
          ),
    ]..sort((a, b) => b.session.updatedAt.compareTo(a.session.updatedAt));
    if (limit != null && limit > 0 && result.length > limit) {
      return result.sublist(0, limit);
    }
    return result;
  }

  /// Reads a session's redacted snapshot without acquiring a write lease and
  /// without mutating or quarantining the file on transient I/O/parse errors.
  Future<AgentSessionSnapshot?> readSnapshot(String sessionId) async {
    if (!isValidSessionId(sessionId)) return null;
    try {
      final file = await snapshotFile(sessionId);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      final snapshot = AgentSessionSnapshot.fromJson(decoded);
      if (snapshot.sessionId != sessionId) return null;
      return snapshot;
    } catch (_) {
      return null;
    }
  }

  /// Searches across historical sessions (titles, transcript messages, plans,
  /// and redacted tool summaries) in reverse chronological order.
  Future<List<AgentSessionSearchHit>> searchSessions(
    String query, {
    String? excludeSessionId,
    int limit = 10,
    int maxSessionsToScan = 60,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const [];
    final terms = trimmed
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList(growable: false);
    if (terms.isEmpty) return const [];

    final all = await listAll(
      excludeSessionId: excludeSessionId,
      limit: maxSessionsToScan,
    );
    final hits = <AgentSessionSearchHit>[];
    for (final summary in all) {
      if (hits.length >= limit) break;
      final session = summary.session;
      final titleMatch = _extractMatchSnippet(session.title, terms);
      if (titleMatch != null) {
        hits.add(
          AgentSessionSearchHit(
            session: session,
            inUse: summary.inUse,
            source: 'title',
            snippet: titleMatch,
          ),
        );
        continue;
      }
      final snapshot = await readSnapshot(session.id);
      if (snapshot == null) continue;
      final hit = _matchSnapshot(summary, snapshot, terms);
      if (hit != null) hits.add(hit);
    }
    return hits;
  }

  static AgentSessionSearchHit? _matchSnapshot(
    AgentSessionSummary summary,
    AgentSessionSnapshot snapshot,
    List<String> terms,
  ) {
    // Search most recent messages first so recent conclusions surface first.
    for (var i = snapshot.items.length - 1; i >= 0; i--) {
      final item = snapshot.items[i];
      final snippet = _extractMatchSnippet(item.content, terms);
      if (snippet != null) {
        return AgentSessionSearchHit(
          session: summary.session,
          inUse: summary.inUse,
          source: 'message:${item.role}',
          snippet: snippet,
        );
      }
    }
    for (final step in snapshot.plan) {
      final text = step['step'] ?? '';
      final snippet = _extractMatchSnippet(text, terms);
      if (snippet != null) {
        return AgentSessionSearchHit(
          session: summary.session,
          inUse: summary.inUse,
          source: 'plan',
          snippet: snippet,
        );
      }
    }
    for (var i = snapshot.toolHistory.length - 1; i >= 0; i--) {
      final line = snapshot.toolHistory[i];
      final snippet = _extractMatchSnippet(line, terms);
      if (snippet != null) {
        return AgentSessionSearchHit(
          session: summary.session,
          inUse: summary.inUse,
          source: 'tool',
          snippet: snippet,
        );
      }
    }
    return null;
  }

  static String? _extractMatchSnippet(String text, List<String> terms) {
    if (text.isEmpty) return null;
    final lower = text.toLowerCase();
    var firstIndex = -1;
    for (final term in terms) {
      final idx = lower.indexOf(term);
      if (idx == -1) return null;
      if (firstIndex == -1 || idx < firstIndex) firstIndex = idx;
    }
    final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.length <= 160) return normalized;
    final normLower = normalized.toLowerCase();
    final pos = normLower.indexOf(terms.first);
    final anchor = pos >= 0 ? pos : 0;
    final start = (anchor - 50).clamp(0, normalized.length);
    final end = (start + 160).clamp(0, normalized.length);
    final prefix = start > 0 ? '…' : '';
    final suffix = end < normalized.length ? '…' : '';
    return '$prefix${normalized.substring(start, end)}$suffix';
  }

  Future<AgentSessionLease> acquire(String id) async {
    final sessions = await _read();
    final session = sessions.where((session) => session.id == id).firstOrNull;
    if (session == null) throw AgentSessionUnavailableException(id);
    return _acquire(session);
  }

  Future<void> touch(String id, {String? title}) async {
    final sessions = await _read();
    final index = sessions.indexWhere((session) => session.id == id);
    if (index == -1) throw AgentSessionUnavailableException(id);
    sessions[index] = sessions[index].copyWith(
      title: title == null || title.isEmpty ? null : title,
      updatedAt: DateTime.now().toUtc(),
    );
    await _write(sessions);
  }

  Future<void> delete(String id) async {
    final index = await _index();
    if (_leasesFor(index).containsKey(id)) {
      throw AgentSessionUnavailableException(id);
    }
    final sessions = await _read();
    final remaining = sessions.where((session) => session.id != id).toList();
    if (remaining.length == sessions.length) {
      throw AgentSessionUnavailableException(id);
    }
    await _write(remaining);
    if (isValidSessionId(id)) {
      try {
        final snapshot = await snapshotFile(id);
        if (await snapshot.exists()) await snapshot.delete();
      } catch (_) {}
    }
  }

  Future<AgentSessionLease> _acquire(AgentSessionDescriptor session) async {
    final leases = _leasesFor(await _index());
    if (leases.containsKey(session.id)) {
      throw AgentSessionUnavailableException(session.id);
    }
    final token = _newToken();
    leases[session.id] = token;
    return AgentSessionLease._(this, session, token);
  }

  void _release(String id, String token) {
    for (final leases in _leasesByIndex.values) {
      if (leases[id] == token) {
        leases.remove(id);
        return;
      }
    }
  }

  Future<List<AgentSessionDescriptor>> _read() async {
    final file = await _index();
    if (!await file.exists()) return [];
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map || decoded['version'] != _schemaVersion) {
        throw const FormatException('Unsupported agent session registry');
      }
      final sessions = decoded['sessions'];
      if (sessions is! List) throw const FormatException('Invalid registry');
      return [
        for (final session in sessions)
          AgentSessionDescriptor.fromJson(session),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _write(List<AgentSessionDescriptor> sessions) async {
    final file = await _index();
    await file.parent.create(recursive: true);
    final temp = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await temp.writeAsString(
        jsonEncode({
          'version': _schemaVersion,
          'sessions': sessions.map((session) => session.toJson()).toList(),
        }),
        flush: true,
      );
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<File> _index() async {
    final override = indexFile;
    if (override != null) return override;
    final data = await appDataDir();
    return File('${data.path}/agent-sessions/index.json');
  }

  Map<String, String> _leasesFor(File index) =>
      _leasesByIndex.putIfAbsent(index.absolute.path, () => {});

  String _newId() => 'session-${_hex(12)}';
  String _newToken() => _hex(16);

  String _hex(int bytes) => List<int>.generate(
    bytes,
    (_) => Random.secure().nextInt(256),
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

extension<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
