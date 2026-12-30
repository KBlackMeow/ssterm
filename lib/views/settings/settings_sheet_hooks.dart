// ignore_for_file: invalid_use_of_protected_member

part of 'settings_sheet.dart';

// ───────────────────────────────────────────────────────────────────────────
// Hooks settings tab (desktop-only) — global `~/.ssterm/hooks.json` CRUD,
// one-click test execution, and per-hook opt-in switches for skill hooks.
// ───────────────────────────────────────────────────────────────────────────

extension _HooksSettingsExt on _SettingsPageState {
  Future<void> _loadHooksConfig() async {
    if (_hooksLoading) return;
    setState(() => _hooksLoading = true);
    try {
      await SkillService.startupReady;
      final loaded = await _hookConfigStore.load();
      if (!mounted) return;
      setState(() {
        _hookConfig = loaded;
        _hooksLoaded = true;
      });
    } finally {
      if (mounted) setState(() => _hooksLoading = false);
    }
  }

  Future<void> _saveHooksConfig(AgentHookConfiguration next) async {
    setState(() => _hookConfig = next);
    await _hookConfigStore.save(next);
  }

  Widget _buildHooksTab() {
    final config = _hookConfig;
    final globalHooks = config.effectiveGlobalHooks;
    final skillHooks = config.effectiveSkillHooks;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionTitle('Overview'),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: _kSurface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: _kDivider),
          ),
          child: const Text(
            'Runs lightweight desktop lifecycle hooks (Claude Code JSON '
            'protocol over stdin/stdout). Exit 0 allows (with optional '
            'additionalContext), exit 2 blocks, and timeouts or other errors '
            'fail-open. PreToolUse hooks never modify arguments and cannot '
            'bypass SSTerm safety rules. Global config: ~/.ssterm/hooks.json.',
            style: TextStyle(color: _kFgMuted, fontSize: 12, height: 1.4),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: _sectionTitle('Global Hooks')),
            TextButton.icon(
              key: const Key('settings-hooks-reload'),
              onPressed: _hooksLoading ? null : _loadHooksConfig,
              icon: const Icon(Icons.refresh, size: 14),
              label: const Text('Reload', style: TextStyle(fontSize: 12)),
              style: TextButton.styleFrom(
                foregroundColor: _kFgMuted,
                minimumSize: const Size(0, 28),
              ),
            ),
            TextButton.icon(
              key: const Key('settings-hooks-add'),
              onPressed: () => _showHookEditorDialog(),
              icon: const Icon(Icons.add, size: 15),
              label: const Text('Add Hook', style: TextStyle(fontSize: 12)),
              style: TextButton.styleFrom(
                foregroundColor: _kAccent,
                minimumSize: const Size(0, 28),
              ),
            ),
          ],
        ),
        _consoleSurface(
          child: _hooksLoading && !_hooksLoaded
              ? const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                )
              : globalHooks.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: Text(
                    'No global hooks configured. Click "Add Hook" to create '
                    'one in ~/.ssterm/hooks.json.',
                    style: TextStyle(color: _kFgMuted, fontSize: 11.5),
                  ),
                )
              : Column(
                  children: [
                    for (var i = 0; i < globalHooks.length; i++) ...[
                      if (i > 0) const Divider(height: 1, color: _kDivider),
                      _buildHookRow(globalHooks[i]),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 16),
        _sectionTitle('Skill Hooks (Opt-in)'),
        _consoleSurface(
          child: skillHooks.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: Text(
                    'No hooks.json files found in installed skills '
                    '(~/.ssterm/skills or ~/.agents/skills).',
                    style: TextStyle(color: _kFgMuted, fontSize: 11.5),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Padding(
                      padding: EdgeInsets.fromLTRB(12, 10, 12, 6),
                      child: Text(
                        'Skill-supplied hooks are disabled by default for '
                        'security. Review each command before enabling.',
                        style: TextStyle(
                          color: _kFgMuted,
                          fontSize: 11,
                          height: 1.35,
                        ),
                      ),
                    ),
                    for (final hook in skillHooks) ...[
                      const Divider(height: 1, color: _kDivider),
                      _buildHookRow(hook),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Widget _buildHookRow(AgentHookEntry hook) {
    final testing = _testingHookIds.contains(hook.id);
    final testSummary = _hookTestSummaries[hook.id];
    final isSkill = hook.source == AgentHookSource.skill;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: _kAccent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  hook.event.wireName,
                  style: const TextStyle(
                    color: _kAccent,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'JetBrainsMono',
                  ),
                ),
              ),
              if (hook.matcher != null && hook.matcher!.trim().isNotEmpty) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: _kSheetBg,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: _kDivider),
                  ),
                  child: Text(
                    hook.matcher!,
                    style: const TextStyle(
                      color: _kFg,
                      fontSize: 10,
                      fontFamily: 'JetBrainsMono',
                    ),
                  ),
                ),
              ],
              if (isSkill && hook.skillId != null) ...[
                const SizedBox(width: 6),
                Text(
                  'skill:${hook.skillId}',
                  style: const TextStyle(
                    color: _kFgMuted,
                    fontSize: 10,
                    fontFamily: 'JetBrainsMono',
                  ),
                ),
              ],
              const Spacer(),
              IconButton(
                tooltip: 'Test run hook',
                icon: testing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 1.5),
                      )
                    : const Icon(Icons.play_arrow_outlined, size: 17),
                color: _kAccent,
                visualDensity: VisualDensity.compact,
                onPressed: testing ? null : () => _testRunHook(hook),
              ),
              if (!isSkill) ...[
                IconButton(
                  tooltip: 'Edit hook',
                  icon: const Icon(Icons.edit_outlined, size: 15),
                  color: _kFgMuted,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _showHookEditorDialog(existing: hook),
                ),
                IconButton(
                  tooltip: 'Delete hook',
                  icon: const Icon(Icons.delete_outline, size: 15),
                  color: _kFgMuted,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _deleteGlobalHook(hook),
                ),
              ],
              Switch(
                value: hook.enabled,
                activeThumbColor: _kAccent,
                onChanged: (v) => _toggleHookEnabled(hook, v),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            hook.command,
            style: TextStyle(
              color: hook.enabled ? _kFg : _kFgMuted,
              fontSize: 11.5,
              fontFamily: 'JetBrainsMono',
            ),
          ),
          if (testSummary != null) ...[
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _kSheetBg,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: _kDivider),
              ),
              child: Text(
                testSummary,
                style: const TextStyle(
                  color: _kFgMuted,
                  fontSize: 10.5,
                  fontFamily: 'JetBrainsMono',
                  height: 1.35,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _toggleHookEnabled(AgentHookEntry hook, bool enabled) async {
    if (hook.source == AgentHookSource.skill) {
      final nextEnabled = Set<String>.of(_hookConfig.enabledSkillHookIds);
      if (enabled) {
        nextEnabled.add(hook.id);
      } else {
        nextEnabled.remove(hook.id);
      }
      await _saveHooksConfig(
        _hookConfig.copyWith(enabledSkillHookIds: nextEnabled),
      );
      return;
    }

    final nextDisabled = Set<String>.of(_hookConfig.disabledGlobalIds);
    if (enabled) {
      nextDisabled.remove(hook.id);
    } else {
      nextDisabled.add(hook.id);
    }
    final nextGlobals = [
      for (final item in _hookConfig.globalHooks)
        item.id == hook.id ? item.copyWith(enabled: enabled) : item,
    ];
    await _saveHooksConfig(
      _hookConfig.copyWith(
        globalHooks: nextGlobals,
        disabledGlobalIds: nextDisabled,
      ),
    );
  }

  Future<void> _deleteGlobalHook(AgentHookEntry hook) async {
    final nextGlobals = _hookConfig.globalHooks
        .where((item) => item.id != hook.id)
        .toList();
    final nextDisabled = Set<String>.of(_hookConfig.disabledGlobalIds)
      ..remove(hook.id);
    await _saveHooksConfig(
      _hookConfig.copyWith(
        globalHooks: nextGlobals,
        disabledGlobalIds: nextDisabled,
      ),
    );
  }

  Future<void> _testRunHook(AgentHookEntry hook) async {
    setState(() => _testingHookIds.add(hook.id));
    try {
      final runner = AgentHookRunner.fromStore(_hookConfigStore);
      final result = await runner.testRun(hook);
      if (!mounted) return;
      final status = result.timedOut
          ? 'TIMEOUT (fail-open)'
          : result.outcome.blocked
          ? 'BLOCKED (${result.outcome.reason ?? 'exit ${result.exitCode}'})'
          : 'ALLOW (exit ${result.exitCode})';
      final lines = <String>[
        '$status • ${result.elapsedMs}ms',
        if (result.outcome.combinedAdditionalContext.isNotEmpty)
          'context: ${result.outcome.combinedAdditionalContext}',
        if (result.stdoutText.trim().isNotEmpty)
          'stdout: ${result.stdoutText.trim()}',
        if (result.stderrText.trim().isNotEmpty)
          'stderr: ${result.stderrText.trim()}',
      ];
      setState(() => _hookTestSummaries[hook.id] = lines.join('\n'));
    } finally {
      if (mounted) setState(() => _testingHookIds.remove(hook.id));
    }
  }

  Future<void> _showHookEditorDialog({AgentHookEntry? existing}) async {
    var selectedEvent = existing?.event ?? AgentHookEvent.preToolUse;
    final matcherCtrl = TextEditingController(text: existing?.matcher ?? '');
    final commandCtrl = TextEditingController(text: existing?.command ?? '');
    final timeoutCtrl = TextEditingController(
      text: (existing?.timeoutMs ?? AgentHookEntry.defaultTimeoutMs).toString(),
    );
    final saved = await showDialog<AgentHookEntry>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: _kSurface,
          title: Text(
            existing == null ? 'Add Global Hook' : 'Edit Global Hook',
            style: const TextStyle(color: _kFg),
          ),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _settingsDropdown<AgentHookEvent>(
                  value: selectedEvent,
                  label: 'Lifecycle Event',
                  items: [
                    for (final ev in AgentHookEvent.values)
                      DropdownMenuItem(value: ev, child: Text(ev.wireName)),
                  ],
                  onChanged: (v) {
                    if (v != null) setDialogState(() => selectedEvent = v);
                  },
                ),
                const SizedBox(height: 10),
                if (selectedEvent == AgentHookEvent.preToolUse ||
                    selectedEvent == AgentHookEvent.postToolUse) ...[
                  TextField(
                    controller: matcherCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Tool Matcher (optional, e.g. Bash|Write)',
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                TextField(
                  controller: commandCtrl,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Shell Command (reads JSON on stdin)',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: timeoutCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Timeout (ms, 500–60000)',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                final cmd = commandCtrl.text.trim();
                if (cmd.isEmpty) return;
                final parsedTimeout =
                    int.tryParse(timeoutCtrl.text.trim()) ??
                    AgentHookEntry.defaultTimeoutMs;
                final matcher = matcherCtrl.text.trim();
                final id =
                    existing?.id ??
                    'hook-${DateTime.now().microsecondsSinceEpoch}';
                Navigator.pop(
                  context,
                  AgentHookEntry(
                    id: id,
                    event: selectedEvent,
                    matcher: matcher.isEmpty ? null : matcher,
                    command: cmd,
                    timeoutMs: parsedTimeout.clamp(
                      500,
                      AgentHookEntry.maxTimeoutMs,
                    ),
                    enabled: existing?.enabled ?? true,
                    source: AgentHookSource.global,
                  ),
                );
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    matcherCtrl.dispose();
    commandCtrl.dispose();
    timeoutCtrl.dispose();
    if (saved == null) return;
    final nextGlobals = existing == null
        ? [..._hookConfig.globalHooks, saved]
        : [
            for (final item in _hookConfig.globalHooks)
              item.id == existing.id ? saved : item,
          ];
    await _saveHooksConfig(_hookConfig.copyWith(globalHooks: nextGlobals));
  }
}
