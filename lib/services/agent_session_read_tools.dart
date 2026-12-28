import 'agent_session_registry.dart';
import 'agent_session_store.dart';

/// Read-only Agent tool executor for recalling past or concurrent sessions
/// across tabs (`list_sessions`, `search_sessions`, `read_session`).
///
/// Always excludes [currentSessionId], validates session ids strictly, and
/// caps output size so cross-session recall never floods the active context.
class AgentSessionReadTools {
  AgentSessionReadTools({
    required this.registry,
    required this.currentSessionId,
    this.maxChars = 10000,
  });

  final AgentSessionRegistry registry;
  final String currentSessionId;
  final int maxChars;

  static const Set<String> toolNames = {
    'list_sessions',
    'search_sessions',
    'read_session',
  };

  Future<({String content, bool isError})> execute(
    String name,
    Map<String, Object?> arguments,
  ) async {
    return switch (name) {
      'list_sessions' => _listSessions(arguments),
      'search_sessions' => _searchSessions(arguments),
      'read_session' => _readSession(arguments),
      _ => (content: 'Unknown session tool: $name', isError: true),
    };
  }

  Future<({String content, bool isError})> _listSessions(
    Map<String, Object?> arguments,
  ) async {
    final query = arguments['query'] as String?;
    final rawLimit = arguments['limit'];
    final limit = (rawLimit is int ? rawLimit : 20).clamp(1, 50);
    final sessions = await registry.listAll(
      excludeSessionId: currentSessionId,
      query: query,
      limit: limit,
    );
    if (sessions.isEmpty) {
      return (
        content: query != null && query.trim().isNotEmpty
            ? 'No other sessions matched title filter "${query.trim()}".'
            : 'No other historical or active sessions found.',
        isError: false,
      );
    }
    final buf = StringBuffer('Other sessions (${sessions.length}):\n');
    for (final s in sessions) {
      final status = s.inUse ? 'active in another tab' : 'idle';
      final ts = s.session.updatedAt.toUtc().toIso8601String();
      buf.writeln(
        '- id=${s.session.id} | status=$status | updated=$ts | title=${s.session.title}',
      );
    }
    buf.write(
      '\nUse `read_session(session_id)` to inspect details (read-only).',
    );
    return (content: _truncate(buf.toString()), isError: false);
  }

  Future<({String content, bool isError})> _searchSessions(
    Map<String, Object?> arguments,
  ) async {
    final query = (arguments['query'] as String?)?.trim() ?? '';
    if (query.isEmpty) {
      return (content: 'Missing required parameter: query', isError: true);
    }
    final rawLimit = arguments['limit'];
    final limit = (rawLimit is int ? rawLimit : 10).clamp(1, 25);
    final hits = await registry.searchSessions(
      query,
      excludeSessionId: currentSessionId,
      limit: limit,
    );
    if (hits.isEmpty) {
      return (
        content: 'No other sessions matched "$query".',
        isError: false,
      );
    }
    final buf = StringBuffer(
      'Matched ${hits.length} session(s) for "$query":\n',
    );
    for (final hit in hits) {
      final status = hit.inUse ? 'active in another tab' : 'idle';
      final ts = hit.session.updatedAt.toUtc().toIso8601String();
      buf.writeln(
        '- id=${hit.session.id} | status=$status | updated=$ts | title=${hit.session.title}',
      );
      buf.writeln('  match(${hit.source}): ${hit.snippet}');
    }
    buf.write(
      '\nUse `read_session(session_id)` to inspect full context (read-only).',
    );
    return (content: _truncate(buf.toString()), isError: false);
  }

  Future<({String content, bool isError})> _readSession(
    Map<String, Object?> arguments,
  ) async {
    final sessionId = (arguments['session_id'] as String?)?.trim() ?? '';
    if (sessionId.isEmpty) {
      return (content: 'Missing required parameter: session_id', isError: true);
    }
    if (!AgentSessionRegistry.isValidSessionId(sessionId)) {
      return (content: 'Invalid session_id: $sessionId', isError: true);
    }
    if (sessionId == currentSessionId) {
      return (
        content:
            'Cannot read the current session via read_session; it is already in your active context.',
        isError: true,
      );
    }
    final all = await registry.listAll(excludeSessionId: currentSessionId);
    final summary = all.where((s) => s.session.id == sessionId).firstOrNull;
    final snapshot = await registry.readSnapshot(sessionId);
    if (snapshot == null) {
      return (
        content: 'Session "$sessionId" was not found or has no saved snapshot yet.',
        isError: true,
      );
    }
    final rawOffset = arguments['offset'];
    final rawLimit = arguments['limit'];
    final offset = (rawOffset is int ? rawOffset : 0).clamp(0, snapshot.items.length);
    final limit = (rawLimit is int ? rawLimit : 20).clamp(1, 64);

    return (
      content: _truncate(
        formatSnapshot(
          snapshot,
          title: summary?.session.title,
          inUse: summary?.inUse ?? false,
          offset: offset,
          limit: limit,
        ),
      ),
      isError: false,
    );
  }

  static String formatSnapshot(
    AgentSessionSnapshot snapshot, {
    String? title,
    bool inUse = false,
    int offset = 0,
    int limit = 20,
  }) {
    final buf = StringBuffer();
    buf.writeln('<historical_session_reference read_only="true">');
    buf.writeln('session_id: ${snapshot.sessionId}');
    if (title != null && title.isNotEmpty) buf.writeln('title: $title');
    buf.writeln('status: ${inUse ? 'active_in_another_tab' : 'idle'}');
    buf.writeln('saved_at: ${snapshot.savedAt.toUtc().toIso8601String()}');
    buf.writeln('total_messages: ${snapshot.items.length}');

    if (snapshot.plan.isNotEmpty) {
      buf.writeln('\nPlan:');
      for (final step in snapshot.plan) {
        buf.writeln('- [${step['status'] ?? 'pending'}] ${step['step'] ?? ''}');
      }
    }

    if (snapshot.items.isNotEmpty && offset < snapshot.items.length) {
      final end = (offset + limit).clamp(offset, snapshot.items.length);
      buf.writeln('\nMessages (${offset + 1}..$end of ${snapshot.items.length}):');
      for (var i = offset; i < end; i++) {
        final item = snapshot.items[i];
        buf.writeln('[${i + 1}] ${item.role}: ${item.content}');
      }
      if (end < snapshot.items.length) {
        buf.writeln(
          '... (${snapshot.items.length - end} more messages; pass offset=$end to continue)',
        );
      }
    }

    if (snapshot.toolHistory.isNotEmpty) {
      buf.writeln('\nRecent tool summaries (${snapshot.toolHistory.length}):');
      for (final line in snapshot.toolHistory) {
        buf.writeln('- $line');
      }
    }

    buf.write('</historical_session_reference>');
    return buf.toString();
  }

  String _truncate(String value) {
    if (value.length <= maxChars) return value;
    return '${value.substring(0, maxChars)}\n…[truncated at $maxChars chars]';
  }
}

extension<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
