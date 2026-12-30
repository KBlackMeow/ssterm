import 'dart:convert';
import 'dart:io';

import '../utils/app_dir.dart';
import 'agent_tool_contract.dart';
import 'secret_redactor.dart';

/// A versioned, inert transcript snapshot. It intentionally excludes raw
/// provider tool payloads so nothing becomes executable after an app restart,
/// while optionally retaining redacted, read-only execution summaries and the
/// latest task plan checklist for continuity.
class AgentSessionSnapshot {
  const AgentSessionSnapshot({
    required this.sessionId,
    required this.savedAt,
    required this.items,
    this.plan = const [],
    this.toolHistory = const [],
    this.runState,
  });

  static const schemaVersion = 1;
  static const maxItems = 64;
  static const maxItemCharacters = 12000;
  static const maxToolHistory = 40;

  final String sessionId;
  final DateTime savedAt;
  final List<AgentSessionTranscriptItem> items;

  /// Latest inert `update_plan` checklist steps (`{step, status}`).
  final List<Map<String, String>> plan;

  /// Compact, DLP-redacted one-line read-only summaries of past tool actions.
  final List<String> toolHistory;

  /// Structured evidence-run state, inert on restore until a controller
  /// explicitly elects to resume it. Provider tool records stay excluded.
  final Map<String, Object?>? runState;

  /// Renders the persisted plan & read-only tool history into a single inert
  /// context block that can be injected on session restore, or null if empty.
  ///
  /// When a persisted plan exists and every step is already `completed`, the
  /// previous task finished cleanly — suppress the stale checklist and old
  /// tool history so a brand-new user request in the restored session is not
  /// polluted by the completed task's state.
  String? restoredStateBlock() {
    final allCompleted =
        plan.isNotEmpty &&
        plan.every((step) => (step['status'] ?? '') == 'completed');
    if (allCompleted) return null;
    if (plan.isEmpty && toolHistory.isEmpty) return null;
    final buf = StringBuffer('<restored_session_state>\n');
    if (plan.isNotEmpty) {
      buf.writeln('Previous plan checklist:');
      for (final step in plan) {
        buf.writeln('- [${step['status'] ?? 'pending'}] ${step['step'] ?? ''}');
      }
    }
    if (toolHistory.isNotEmpty) {
      if (plan.isNotEmpty) buf.writeln();
      buf.writeln('Recent completed tool actions (inert summary):');
      for (final line in toolHistory) {
        buf.writeln('- $line');
      }
    }
    buf.write('</restored_session_state>');
    return buf.toString();
  }

  factory AgentSessionSnapshot.fromHistory({
    required String sessionId,
    required Iterable<AgentConversationItem> history,
    List<Map<String, String>> plan = const [],
    Map<String, Object?>? runState,
    DateTime? savedAt,
  }) {
    final historyList = history.toList(growable: false);
    final items = <AgentSessionTranscriptItem>[];
    final toolSummaries = <String>[];
    for (var i = 0; i < historyList.length; i++) {
      final item = historyList[i];
      if (item.toolCalls.isNotEmpty) {
        final nextResults = i + 1 < historyList.length
            ? historyList[i + 1].toolResults
            : const <AgentToolResult>[];
        final resultById = {for (final r in nextResults) r.toolCallId: r};
        for (final call in item.toolCalls) {
          if (call.name == 'update_plan') continue;
          final res = resultById[call.id];
          final status = res == null
              ? 'unrecorded'
              : res.isError
              ? 'error'
              : 'ok';
          final summary = _summarizeToolCall(call, status);
          if (summary != null) toolSummaries.add(summary);
        }
        continue;
      }
      if (item.toolResults.isNotEmpty) continue;
      final role = item.role;
      final content = item.content;
      if (role == null || content == null || !_isSafeRole(role)) continue;
      final cleaned = _removeRuntimeContext(content);
      if (cleaned.trim().isEmpty) continue;
      items.add(
        AgentSessionTranscriptItem(
          role: role,
          content: _truncate(SecretRedactor.redact(cleaned)),
          timestamp: item.timestamp?.toUtc(),
        ),
      );
    }
    final start = items.length > maxItems ? items.length - maxItems : 0;
    final toolStart = toolSummaries.length > maxToolHistory
        ? toolSummaries.length - maxToolHistory
        : 0;
    return AgentSessionSnapshot(
      sessionId: sessionId,
      savedAt: (savedAt ?? DateTime.now()).toUtc(),
      items: List.unmodifiable(items.sublist(start)),
      plan: List.unmodifiable([
        for (final s in plan.take(30))
          {
            'step': SecretRedactor.redact((s['step'] ?? '').trim()),
            'status': (s['status'] ?? 'pending').trim(),
          },
      ]),
      toolHistory: List.unmodifiable(toolSummaries.sublist(toolStart)),
      runState: runState == null ? null : Map.unmodifiable(runState),
    );
  }

  static String? _summarizeToolCall(AgentToolCall call, String status) {
    final args = call.arguments;
    final target = switch (call.name) {
      'bash' => args['command']?.toString(),
      'read_file' || 'write_file' || 'edit_file' || 'list_dir' || 'read_image' =>
        args['path']?.toString(),
      'grep_file' || 'grep_dir' =>
        '${args['path'] ?? '.'} /${args['pattern'] ?? ''}/',
      'glob_files' => '${args['path'] ?? '.'} ${args['pattern'] ?? ''}',
      'read_output' || 'grep_output' => 'artifact=${args['id'] ?? ''}',
      'web_search' => args['query']?.toString(),
      'use_skill' => args['skill_id']?.toString(),
      'mcp' => '${args['server'] ?? ''}/${args['tool'] ?? ''}',
      _ => null,
    };
    final cleanTarget = target == null
        ? ''
        : SecretRedactor.redact(target).replaceAll(RegExp(r'\s+'), ' ').trim();
    final clipped = cleanTarget.length <= 120
        ? cleanTarget
        : '${cleanTarget.substring(0, 119)}…';
    return clipped.isEmpty
        ? '${call.name} ($status)'
        : '${call.name}: $clipped ($status)';
  }

  factory AgentSessionSnapshot.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Snapshot must be an object');
    if (raw['version'] != schemaVersion) {
      throw const FormatException('Unsupported agent session snapshot version');
    }
    final sessionId = raw['sessionId'];
    final savedAt = raw['savedAt'];
    final rawItems = raw['items'];
    final rawRunState = raw['runState'];
    if (sessionId is! String ||
        sessionId.isEmpty ||
        savedAt is! String ||
        rawItems is! List ||
        rawItems.length > maxItems) {
      throw const FormatException('Invalid agent session snapshot');
    }
    if (rawRunState != null && rawRunState is! Map) {
      throw const FormatException('Invalid structured run state');
    }
    final parsedSavedAt = DateTime.tryParse(savedAt);
    if (parsedSavedAt == null) throw const FormatException('Invalid save time');
    final parsedPlan = <Map<String, String>>[];
    final rawPlan = raw['plan'];
    if (rawPlan is List) {
      for (final entry in rawPlan.take(30)) {
        if (entry is Map &&
            entry['step'] is String &&
            entry['status'] is String) {
          parsedPlan.add({
            'step': entry['step'] as String,
            'status': entry['status'] as String,
          });
        }
      }
    }
    final parsedToolHistory = <String>[];
    final rawTools = raw['toolHistory'];
    if (rawTools is List) {
      for (final entry in rawTools.take(maxToolHistory)) {
        if (entry is String && entry.isNotEmpty) {
          parsedToolHistory.add(entry);
        }
      }
    }
    return AgentSessionSnapshot(
      sessionId: sessionId,
      savedAt: parsedSavedAt.toUtc(),
      items: List.unmodifiable([
        for (final item in rawItems) AgentSessionTranscriptItem.fromJson(item),
      ]),
      plan: List.unmodifiable(parsedPlan),
      toolHistory: List.unmodifiable(parsedToolHistory),
      runState: rawRunState == null
          ? null
          : Map<String, Object?>.from(rawRunState),
    );
  }

  Map<String, Object?> toJson() {
    final encoded = <String, Object?>{
      'version': schemaVersion,
      'sessionId': sessionId,
      'savedAt': savedAt.toUtc().toIso8601String(),
      'items': items.map((item) => item.toJson()).toList(growable: false),
      if (plan.isNotEmpty) 'plan': plan,
      if (toolHistory.isNotEmpty) 'toolHistory': toolHistory,
    };
    final state = runState;
    if (state != null) encoded['runState'] = state;
    return encoded;
  }

  static bool _isSafeRole(String role) => role == 'user' || role == 'assistant';

  static String _truncate(String value) {
    if (value.length <= maxItemCharacters) return value;
    return '${value.substring(0, maxItemCharacters)}\n[Persisted transcript truncated]';
  }

  static String _removeRuntimeContext(String value) => value
      .replaceAll(RegExp(r'<session_context>[\s\S]*?</session_context>\s*'), '')
      .replaceAll(
        RegExp(r'<command_environment>[\s\S]*?</command_environment>\s*'),
        '',
      )
      .replaceAll(
        RegExp(
          r'<restored_session_state>[\s\S]*?</restored_session_state>\s*',
        ),
        '',
      );
}

/// 持久化 transcript 中的一项，保留角色和序列化内容，供恢复会话时重建 provider
/// 对话历史。
class AgentSessionTranscriptItem {
  const AgentSessionTranscriptItem({
    required this.role,
    required this.content,
    this.timestamp,
  });

  final String role;
  final String content;
  final DateTime? timestamp;

  factory AgentSessionTranscriptItem.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid transcript item');
    final role = raw['role'];
    final content = raw['content'];
    if (role is! String ||
        !AgentSessionSnapshot._isSafeRole(role) ||
        content is! String ||
        content.length > AgentSessionSnapshot.maxItemCharacters + 64) {
      throw const FormatException('Invalid transcript item');
    }
    final rawTs = raw['timestamp'];
    final parsedTs = rawTs is String ? DateTime.tryParse(rawTs)?.toUtc() : null;
    return AgentSessionTranscriptItem(
      role: role,
      content: content,
      timestamp: parsedTs,
    );
  }

  AgentConversationItem toConversationItem() => AgentConversationItem.text(
    role: role,
    content: content,
    timestamp: timestamp,
  );

  Map<String, String> toJson() => {
    'role': role,
    'content': content,
    if (timestamp != null) 'timestamp': timestamp!.toUtc().toIso8601String(),
  };
}

/// 描述恢复结果：没有可恢复记录、成功恢复，或因版本/数据问题丢弃记录。
/// 界面可据此决定是否提示用户。
enum AgentSessionLoadState { empty, restored, discarded }

/// 一次 transcript 加载的状态和快照。仅 `restored` 状态含有效恢复内容；
/// 其他状态用于明确区分空会话和被丢弃的数据。
class AgentSessionLoadResult {
  const AgentSessionLoadResult._(this.state, this.snapshot);

  const AgentSessionLoadResult.empty()
    : this._(AgentSessionLoadState.empty, null);
  const AgentSessionLoadResult.discarded()
    : this._(AgentSessionLoadState.discarded, null);
  const AgentSessionLoadResult.restored(AgentSessionSnapshot snapshot)
    : this._(AgentSessionLoadState.restored, snapshot);

  final AgentSessionLoadState state;
  final AgentSessionSnapshot? snapshot;
}

/// File-backed agent snapshots. Every write uses a sibling temporary file and
/// rename so an interruption cannot leave a half-written live snapshot.
class AgentSessionStore {
  AgentSessionStore({this.file, this.sessionId = 'default'});

  final File? file;
  final String sessionId;

  /// Produces a filesystem-safe, stable identifier without exposing the tab
  /// label, working directory, or environment in a filename.
  static String idForScope(String scope) {
    var hash = 0x811c9dc5;
    for (final unit in utf8.encode(scope)) {
      hash = (hash ^ unit) * 0x01000193 & 0xffffffff;
    }
    return 'v1-${hash.toRadixString(16).padLeft(8, '0')}';
  }

  Future<AgentSessionLoadResult> load() async {
    final target = await _file();
    if (!await target.exists()) return const AgentSessionLoadResult.empty();
    try {
      final decoded = jsonDecode(await target.readAsString());
      final snapshot = AgentSessionSnapshot.fromJson(decoded);
      if (snapshot.sessionId != sessionId) {
        throw const FormatException('Session id mismatch');
      }
      return AgentSessionLoadResult.restored(snapshot);
    } catch (_) {
      await _quarantine(target);
      return const AgentSessionLoadResult.discarded();
    }
  }

  Future<void> save(AgentSessionSnapshot snapshot) async {
    if (snapshot.sessionId != sessionId) {
      throw ArgumentError.value(snapshot.sessionId, 'snapshot.sessionId');
    }
    final encoded = const JsonEncoder().convert(snapshot.toJson());
    if (utf8.encode(encoded).length > 256 * 1024) {
      throw const FormatException('Agent session snapshot is too large');
    }
    final target = await _file();
    await target.parent.create(recursive: true);
    final temporary = File(
      '${target.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await temporary.writeAsString(encoded, flush: true);
      await temporary.rename(target.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> clear() async {
    final target = await _file();
    if (await target.exists()) await target.delete();
  }

  Future<File> _file() async {
    final override = file;
    if (override != null) return override;
    final dir = await appDataDir();
    return File('${dir.path}/agent-sessions/$sessionId.json');
  }

  Future<void> _quarantine(File target) async {
    try {
      final quarantined = File(
        '${target.path}.corrupt-${DateTime.now().microsecondsSinceEpoch}',
      );
      await target.rename(quarantined.path);
    } catch (_) {
      // A best-effort quarantine must never make startup fail.
    }
  }
}
