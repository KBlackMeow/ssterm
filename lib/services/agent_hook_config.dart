import 'dart:convert';
import 'dart:io';

import '../models/skill.dart';
import '../utils/app_dir.dart';
import 'skill_service.dart';

/// The 4 core lifecycle events supported by the SSTerm Hook kernel
/// (Claude Code protocol compatible).
enum AgentHookEvent {
  userPromptSubmit('UserPromptSubmit'),
  preToolUse('PreToolUse'),
  postToolUse('PostToolUse'),
  stop('Stop');

  const AgentHookEvent(this.wireName);

  final String wireName;

  static AgentHookEvent? tryParse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final norm = raw.trim().toLowerCase().replaceAll('_', '').replaceAll('-', '');
    return switch (norm) {
      'userpromptsubmit' => AgentHookEvent.userPromptSubmit,
      'pretooluse' => AgentHookEvent.preToolUse,
      'posttooluse' => AgentHookEvent.postToolUse,
      'stop' => AgentHookEvent.stop,
      _ => null,
    };
  }
}

enum AgentHookSource { global, skill }

/// Single hook command entry loaded from `~/.ssterm/hooks.json` or an installed
/// skill directory's `hooks.json` / `hooks/hooks.json`.
class AgentHookEntry {
  const AgentHookEntry({
    required this.id,
    required this.event,
    required this.command,
    this.matcher,
    this.timeoutMs = defaultTimeoutMs,
    this.enabled = true,
    this.source = AgentHookSource.global,
    this.skillId,
    this.workingDirectory,
  });

  static const int defaultTimeoutMs = 10000;
  static const int maxTimeoutMs = 60000;

  final String id;
  final AgentHookEvent event;
  final String? matcher;
  final String command;
  final int timeoutMs;
  final bool enabled;
  final AgentHookSource source;
  final String? skillId;
  final String? workingDirectory;

  AgentHookEntry copyWith({
    String? id,
    AgentHookEvent? event,
    String? matcher,
    bool clearMatcher = false,
    String? command,
    int? timeoutMs,
    bool? enabled,
    AgentHookSource? source,
    String? skillId,
    String? workingDirectory,
  }) => AgentHookEntry(
    id: id ?? this.id,
    event: event ?? this.event,
    matcher: clearMatcher ? null : (matcher ?? this.matcher),
    command: command ?? this.command,
    timeoutMs: (timeoutMs ?? this.timeoutMs).clamp(500, maxTimeoutMs),
    enabled: enabled ?? this.enabled,
    source: source ?? this.source,
    skillId: skillId ?? this.skillId,
    workingDirectory: workingDirectory ?? this.workingDirectory,
  );

  Map<String, Object?> toFlatJson() => {
    'id': id,
    'event': event.wireName,
    if (matcher != null && matcher!.trim().isNotEmpty) 'matcher': matcher,
    'command': command,
    'timeoutMs': timeoutMs,
    'enabled': enabled,
  };

  /// Case-insensitive matcher supporting `*`, empty (match all), pipe-separated
  /// tool names/aliases, and regex patterns.
  bool matchesTool(String? toolName) {
    final m = matcher?.trim();
    if (m == null || m.isEmpty || m == '*') return true;
    if (toolName == null || toolName.trim().isEmpty) return false;
    final candidates = AgentHookToolAliases.candidatesFor(toolName);
    try {
      final re = RegExp('^(?:$m)\$', caseSensitive: false);
      if (candidates.any(re.hasMatch)) return true;
      // Also allow unanchored regex / substring match for Claude Code parity
      // when matcher uses regex metacharacters or MCP prefixes.
      final partial = RegExp(m, caseSensitive: false);
      return candidates.any(partial.hasMatch);
    } catch (_) {
      final lower = m.toLowerCase();
      return candidates.any((c) => c.toLowerCase() == lower);
    }
  }
}

/// Maps SSTerm canonical tool names to common Claude Code / ecosystem aliases
/// so matchers like `Bash`, `Write`, `Edit`, `Read`, `Grep`, `Glob` work
/// seamlessly without rewriting existing hooks.
class AgentHookToolAliases {
  AgentHookToolAliases._();

  static const Map<String, List<String>> _aliases = {
    'bash': ['bash', 'Bash', 'shell', 'Shell', 'terminal'],
    'read_file': ['read_file', 'Read', 'ReadFile'],
    'write_file': ['write_file', 'Write', 'WriteFile'],
    'edit_file': ['edit_file', 'Edit', 'EditFile', 'MultiEdit'],
    'grep_file': ['grep_file', 'Grep', 'GrepFile'],
    'grep_dir': ['grep_dir', 'Grep', 'GrepDir'],
    'glob_files': ['glob_files', 'Glob', 'GlobFiles'],
    'list_dir': ['list_dir', 'LS', 'ListDir'],
    'web_search': ['web_search', 'WebSearch'],
    'ask_user_question': ['ask_user_question', 'AskUserQuestion'],
    'read_image': ['read_image', 'ReadImage'],
    'read_output': ['read_output', 'ReadOutput'],
    'grep_output': ['grep_output', 'GrepOutput'],
    'update_plan': ['update_plan', 'TodoWrite', 'UpdatePlan'],
    'update_notes': ['update_notes', 'UpdateNotes'],
    'explore': ['explore', 'Explore', 'Task', 'Agent'],
    'use_skill': ['use_skill', 'Skill', 'UseSkill'],
    'mcp': ['mcp', 'MCP'],
  };

  static List<String> candidatesFor(String canonicalToolName) {
    final lower = canonicalToolName.trim().toLowerCase();
    final mapped = _aliases[lower];
    if (mapped != null) return mapped;
    return [canonicalToolName];
  }
}

/// Combined snapshot of global hooks and skill-provided hooks, including
/// persisted per-hook enable/disable overrides.
class AgentHookConfiguration {
  const AgentHookConfiguration({
    this.globalHooks = const [],
    this.skillHooks = const [],
    this.disabledGlobalIds = const {},
    this.enabledSkillHookIds = const {},
  });

  final List<AgentHookEntry> globalHooks;
  final List<AgentHookEntry> skillHooks;

  /// Persisted disabled IDs for global hooks.
  final Set<String> disabledGlobalIds;

  /// Persisted opt-in enabled IDs for skill-supplied hooks.
  /// Skill hooks are DISABLED by default for supply-chain safety until the
  /// user explicitly enables them.
  final Set<String> enabledSkillHookIds;

  /// All hooks with effective `enabled` flags resolved.
  List<AgentHookEntry> get effectiveGlobalHooks => [
    for (final h in globalHooks)
      h.copyWith(enabled: h.enabled && !disabledGlobalIds.contains(h.id)),
  ];

  List<AgentHookEntry> get effectiveSkillHooks => [
    for (final h in skillHooks)
      h.copyWith(enabled: enabledSkillHookIds.contains(h.id)),
  ];

  List<AgentHookEntry> activeHooksFor(AgentHookEvent event, {String? toolName}) {
    final out = <AgentHookEntry>[];
    for (final hook in [...effectiveGlobalHooks, ...effectiveSkillHooks]) {
      if (!hook.enabled) continue;
      if (hook.event != event) continue;
      if (event == AgentHookEvent.preToolUse ||
          event == AgentHookEvent.postToolUse) {
        if (!hook.matchesTool(toolName)) continue;
      }
      out.add(hook);
    }
    return out;
  }

  AgentHookConfiguration copyWith({
    List<AgentHookEntry>? globalHooks,
    List<AgentHookEntry>? skillHooks,
    Set<String>? disabledGlobalIds,
    Set<String>? enabledSkillHookIds,
  }) => AgentHookConfiguration(
    globalHooks: globalHooks ?? List.of(this.globalHooks),
    skillHooks: skillHooks ?? List.of(this.skillHooks),
    disabledGlobalIds: disabledGlobalIds ?? Set.of(this.disabledGlobalIds),
    enabledSkillHookIds:
        enabledSkillHookIds ?? Set.of(this.enabledSkillHookIds),
  );
}

/// Discovers, parses, and persists global (`~/.ssterm/hooks.json`) and
/// skill-bundled (`<skillDir>/hooks.json` or `<skillDir>/hooks/hooks.json`)
/// hook definitions in both Claude Code nested and flat JSON formats.
class AgentHookConfigStore {
  AgentHookConfigStore({
    this.globalHooksFile,
    this.skillDirectories,
  });

  final File? globalHooksFile;
  final List<({String skillId, Directory dir})>? skillDirectories;

  File resolveGlobalFileSync() {
    if (globalHooksFile != null) return globalHooksFile!;
    return File('${appBasePath()}/.ssterm/hooks.json');
  }

  Future<File> resolveGlobalFile() async {
    if (globalHooksFile != null) return globalHooksFile!;
    final dir = await appDataDir();
    return File('${dir.path}/hooks.json');
  }

  /// Fast synchronous load used on hot paths (and Flutter widget tests) so
  /// sessions with no configured hooks incur zero async I/O hops.
  AgentHookConfiguration loadSync() {
    final file = resolveGlobalFileSync();
    var globalHooks = <AgentHookEntry>[];
    var disabledGlobalIds = <String>{};
    var enabledSkillHookIds = <String>{};

    if (file.existsSync()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map) {
          globalHooks = parseHooksJson(
            decoded.cast<String, Object?>(),
            source: AgentHookSource.global,
          );
          final rawDisabled = decoded['disabledHookIds'];
          if (rawDisabled is List) {
            disabledGlobalIds = rawDisabled.whereType<String>().toSet();
          }
          final rawEnabledSkills = decoded['enabledSkillHookIds'];
          if (rawEnabledSkills is List) {
            enabledSkillHookIds = rawEnabledSkills.whereType<String>().toSet();
          }
        }
      } catch (_) {
        // Malformed hooks.json must fail-open rather than crashing Agent.
      }
    }

    final skillHooks = _discoverSkillHooksSync();
    return AgentHookConfiguration(
      globalHooks: globalHooks,
      skillHooks: skillHooks,
      disabledGlobalIds: disabledGlobalIds,
      enabledSkillHookIds: enabledSkillHookIds,
    );
  }

  /// Loads global hooks plus auto-discovered skill hooks.
  Future<AgentHookConfiguration> load() async => loadSync();

  /// Persists global hooks and per-hook enable/disable preferences atomically.
  Future<void> save(AgentHookConfiguration config) async {
    final file = await resolveGlobalFile();
    await file.parent.create(recursive: true);
    final payload = <String, Object?>{
      'version': 1,
      'hooks': config.globalHooks.map((h) => h.toFlatJson()).toList(),
      if (config.disabledGlobalIds.isNotEmpty)
        'disabledHookIds': (config.disabledGlobalIds.toList()..sort()),
      if (config.enabledSkillHookIds.isNotEmpty)
        'enabledSkillHookIds': (config.enabledSkillHookIds.toList()..sort()),
    };
    final encoded = const JsonEncoder.withIndent('  ').convert(payload);
    final temp = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await temp.writeAsString('$encoded\n', flush: true);
      if (!Platform.isWindows) {
        try {
          await Process.run('chmod', ['600', temp.path]);
        } catch (_) {}
      }
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) {
        try {
          await temp.delete();
        } catch (_) {}
      }
    }
  }

  List<AgentHookEntry> _discoverSkillHooksSync() {
    final dirs = skillDirectories ?? _installedSkillDirs();
    final found = <AgentHookEntry>[];
    for (final entry in dirs) {
      final candidates = [
        File('${entry.dir.path}/hooks.json'),
        File('${entry.dir.path}/hooks/hooks.json'),
      ];
      for (final file in candidates) {
        if (!file.existsSync()) continue;
        try {
          final decoded = jsonDecode(file.readAsStringSync());
          if (decoded is Map) {
            final entries = parseHooksJson(
              decoded.cast<String, Object?>(),
              source: AgentHookSource.skill,
              skillId: entry.skillId,
              workingDirectory: entry.dir.path,
            );
            found.addAll(entries);
          }
        } catch (_) {
          // Skip malformed skill hooks silently (fail-open).
        }
        break; // Prefer top-level hooks.json over hooks/hooks.json per skill.
      }
    }
    return found;
  }

  static List<({String skillId, Directory dir})> _installedSkillDirs() {
    final out = <({String skillId, Directory dir})>[];
    for (final skill in SkillService.skills) {
      if (skill.source != SkillSource.user &&
          skill.source != SkillSource.shared) {
        continue;
      }
      if (skill.fullPath.isEmpty) continue;
      final parent = File(skill.fullPath).parent;
      out.add((skillId: skill.id, dir: parent));
    }
    return out;
  }

  /// Parses both flat (`"hooks": [...]`) and Claude Code nested
  /// (`"hooks": { "PreToolUse": [ { "matcher": "...", "hooks": [...] } ] }`)
  /// JSON shapes into canonical [AgentHookEntry] items.
  static List<AgentHookEntry> parseHooksJson(
    Map<String, Object?> root, {
    required AgentHookSource source,
    String? skillId,
    String? workingDirectory,
  }) {
    final rawHooks = root['hooks'];
    if (rawHooks == null) return const [];
    final entries = <AgentHookEntry>[];
    var seq = 0;

    String nextId(AgentHookEvent event, Object? explicitId) {
      seq++;
      if (explicitId is String && explicitId.trim().isNotEmpty) {
        return source == AgentHookSource.skill && skillId != null
            ? 'skill:$skillId:${explicitId.trim()}'
            : explicitId.trim();
      }
      return source == AgentHookSource.skill && skillId != null
          ? 'skill:$skillId:${event.wireName}:$seq'
          : 'global:${event.wireName}:$seq';
    }

    int parseTimeoutMs(Map raw) {
      final ms = raw['timeoutMs'];
      if (ms is int && ms > 0) {
        return ms.clamp(500, AgentHookEntry.maxTimeoutMs);
      }
      final sec = raw['timeout'];
      if (sec is num && sec > 0) {
        return (sec * 1000).round().clamp(500, AgentHookEntry.maxTimeoutMs);
      }
      return AgentHookEntry.defaultTimeoutMs;
    }

    if (rawHooks is List) {
      // Flat format
      for (final item in rawHooks) {
        if (item is! Map) continue;
        final event = AgentHookEvent.tryParse(item['event'] as String?);
        final command = item['command'];
        if (event == null || command is! String || command.trim().isEmpty) {
          continue;
        }
        final enabled = source == AgentHookSource.skill
            ? false
            : (item['enabled'] as bool? ?? true);
        entries.add(
          AgentHookEntry(
            id: nextId(event, item['id']),
            event: event,
            matcher: item['matcher'] as String?,
            command: command.trim(),
            timeoutMs: parseTimeoutMs(item),
            enabled: enabled,
            source: source,
            skillId: skillId,
            workingDirectory: workingDirectory,
          ),
        );
      }
      return entries;
    }

    if (rawHooks is Map) {
      // Claude Code nested format: { "PreToolUse": [ { matcher, hooks: [...] } ] }
      for (final mapEntry in rawHooks.entries) {
        final event = AgentHookEvent.tryParse(mapEntry.key.toString());
        if (event == null || mapEntry.value is! List) continue;
        for (final group in mapEntry.value as List) {
          if (group is! Map) continue;
          final groupMatcher = group['matcher'] as String?;
          final nested = group['hooks'];
          if (nested is List) {
            for (final leaf in nested) {
              if (leaf is! Map) continue;
              final type = leaf['type'];
              if (type != null && type != 'command') continue;
              final command = leaf['command'];
              if (command is! String || command.trim().isEmpty) continue;
              final enabled = source == AgentHookSource.skill
                  ? false
                  : (leaf['enabled'] as bool? ?? true);
              entries.add(
                AgentHookEntry(
                  id: nextId(event, leaf['id']),
                  event: event,
                  matcher: (leaf['matcher'] as String?) ?? groupMatcher,
                  command: command.trim(),
                  timeoutMs: parseTimeoutMs(leaf),
                  enabled: enabled,
                  source: source,
                  skillId: skillId,
                  workingDirectory: workingDirectory,
                ),
              );
            }
          } else if (group['command'] is String &&
              (group['command'] as String).trim().isNotEmpty) {
            // Hybrid shorthand inside event map.
            final enabled = source == AgentHookSource.skill
                ? false
                : (group['enabled'] as bool? ?? true);
            entries.add(
              AgentHookEntry(
                id: nextId(event, group['id']),
                event: event,
                matcher: groupMatcher,
                command: (group['command'] as String).trim(),
                timeoutMs: parseTimeoutMs(group),
                enabled: enabled,
                source: source,
                skillId: skillId,
                workingDirectory: workingDirectory,
              ),
            );
          }
        }
      }
    }
    return entries;
  }
}
