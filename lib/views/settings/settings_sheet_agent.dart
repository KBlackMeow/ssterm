// `setState` is `@protected` on the [State] class; calling it from an
// extension method is technically outside an instance member, even though
// `this` is still a [State] subclass at runtime.  The pattern is safe
// because the extension is library-scoped to part-of `settings_sheet.dart`
// and only mixed into `_SettingsPageState`.  Suppress the analyzer noise
// for the file as a whole rather than peppering each call site.
// ignore_for_file: invalid_use_of_protected_member

part of 'settings_sheet.dart';

// ───────────────────────────────────────────────────────────────────────────
// Agent settings tab — providers, models, skills, web search, file write.
//
// Extracted from `settings_sheet.dart` as an extension on the (private)
// `_SettingsPageState` so it keeps direct access to controllers and to the
// settings application helper.  Kept in a part file so private members
// remain library-scoped and there's no need to widen any visibility.
// ───────────────────────────────────────────────────────────────────────────

extension _AgentSettingsExt on _SettingsPageState {
  Widget _buildAgentTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionTitle('Default Provider'),
        _buildDefaultProviderSection(),
        const SizedBox(height: 16),
        _sectionTitle('Display'),
        _buildAgentDisplaySection(),
        const SizedBox(height: 16),
        _sectionTitle('Web Search'),
        _buildWebSearchSection(),
        const SizedBox(height: 16),
        _sectionTitle('File Write'),
        _buildFileWriteSection(),
        const SizedBox(height: 16),
        _sectionTitle('Planning'),
        _buildPlanSection(),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: _sectionTitle('Providers')),
            TextButton.icon(
              key: const Key('settings-add-provider'),
              onPressed: _showAddProviderDialog,
              icon: const Icon(Icons.add, size: 15),
              label: const Text('Add provider'),
              style: TextButton.styleFrom(
                foregroundColor: _kAccent,
                minimumSize: const Size(0, 28),
              ),
            ),
          ],
        ),
        for (final p in _agentConfig.providers) _buildProviderCard(p),
      ],
    );
  }

  Future<void> _showAddProviderDialog() async {
    final name = TextEditingController();
    final url = TextEditingController();
    final model = TextEditingController();
    final apiKey = TextEditingController();
    ProviderProtocol? protocol;
    final provider = await showDialog<ProviderConfig>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: _kSurface,
          title: const Text('Add provider', style: TextStyle(color: _kFg)),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _settingsDropdown<ProviderProtocol>(
                  value: protocol,
                  hint: const Text('Choose a protocol'),
                  items: const [
                    DropdownMenuItem(
                      value: ProviderProtocol.openAiCompatible,
                      child: Text('OpenAI-compatible'),
                    ),
                    DropdownMenuItem(
                      value: ProviderProtocol.anthropicCompatible,
                      child: Text('Claude-compatible'),
                    ),
                  ],
                  onChanged: (value) => setDialogState(() => protocol = value),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: name,
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
                TextField(
                  controller: url,
                  decoration: const InputDecoration(labelText: 'Base URL'),
                ),
                TextField(
                  controller: apiKey,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'API Key (optional, can be added later)',
                  ),
                ),
                TextField(
                  controller: model,
                  decoration: const InputDecoration(
                    labelText: 'Model (optional, can be added later)',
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
                final parsed = Uri.tryParse(url.text.trim());
                if (protocol == null ||
                    name.text.trim().isEmpty ||
                    parsed == null ||
                    !(parsed.isScheme('https') || parsed.isScheme('http'))) {
                  return;
                }
                final slug = name.text
                    .trim()
                    .toLowerCase()
                    .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
                    .replaceAll(RegExp(r'^-+|-+$'), '');
                var id = 'custom-$slug';
                var suffix = 2;
                while (_agentConfig.providers.any((p) => p.id == id)) {
                  id = 'custom-$slug-${suffix++}';
                }
                Navigator.pop(
                  context,
                  ProviderConfig.custom(
                    id: id,
                    displayName: name.text.trim(),
                    protocol: protocol!,
                    baseUrl: url.text.trim(),
                    models: model.text.trim().isEmpty
                        ? const []
                        : [model.text.trim()],
                  ),
                );
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    name.dispose();
    url.dispose();
    model.dispose();
    final key = apiKey.text.trim();
    apiKey.dispose();
    if (provider != null) {
      if (key.isNotEmpty) await ApiKeyStorage.store(provider.id, key);
      if (!mounted) return;
      _registerProvider(provider);
      _apiKeyControllers[provider.id]?.text = key;
    }
  }

  Widget _buildSkillsTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionTitle('Skills'),
        if (SkillService.isStartupLoading)
          FutureBuilder<void>(
            future: SkillService.startupReady,
            builder: (context, snapshot) =>
                snapshot.connectionState == ConnectionState.done
                ? _buildSkillsSection()
                : const Center(child: CircularProgressIndicator()),
          )
        else
          _buildSkillsSection(),
      ],
    );
  }

  Widget _buildMcpTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [_sectionTitle('MCP Servers'), _buildMcpSection()],
    );
  }

  // ── Skills section ─────────────────────────────────────────────────────
  //
  // Lists every skill discovered by [SkillService.init] (asset-bundled,
  // dynamic, `~/.ssterm/skills/<id>/SKILL.md`, AND
  // `~/.agents/skills/<id>/SKILL.md`). Each row toggles
  // whether the LLM is allowed to use the skill this session.
  //
  // The persisted shape is [AgentConfig.enabledSkills] — a whitelist
  // where null means "all enabled".  The UI normalises back to null
  // whenever the user re-enables every skill, so freshly-installed
  // skills auto-show up without an extra click.
  Widget _buildSkillsSection() {
    final skills = SkillService.skills;
    final whitelist = _agentConfig.enabledSkills;
    final allIds = skills.map((s) => s.id).toSet();
    bool isEnabled(String id) => whitelist == null || whitelist.contains(id);
    final enabledCount = skills.where((s) => isEnabled(s.id)).length;

    return DropTarget(
      onDragEntered: (_) => setState(() => _skillDragOver = true),
      onDragExited: (_) => setState(() => _skillDragOver = false),
      onDragDone: (detail) async {
        setState(() => _skillDragOver = false);
        if (detail.files.length != 1) {
          _showSkillImportMessage('一次只能导入一个 Skill ZIP。');
          return;
        }
        await _importSkillZip(detail.files.single.path);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          border: _skillDragOver
              ? Border.all(color: _kAccent, width: 1.5)
              : null,
        ),
        child: _consoleSurface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        skills.isEmpty
                            ? 'No skills installed'
                            : '$enabledCount of ${skills.length} enabled',
                        style: const TextStyle(color: _kFgMuted, fontSize: 11),
                      ),
                    ),
                    TextButton.icon(
                      key: const Key('settings-import-skill'),
                      onPressed: _skillImporting ? null : _pickSkillZip,
                      icon: _skillImporting
                          ? const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.5,
                              ),
                            )
                          : const Icon(Icons.upload_file_outlined, size: 15),
                      label: Text(_skillImporting ? 'Importing' : 'Import ZIP'),
                      style: TextButton.styleFrom(
                        foregroundColor: _kAccent,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 28),
                      ),
                    ),
                    TextButton(
                      onPressed: enabledCount == skills.length
                          ? null
                          : () => _agentApply(
                              _agentConfig.copyWith(resetEnabledSkills: true),
                            ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 28),
                      ),
                      child: const Text(
                        'Enable all',
                        style: TextStyle(color: _kAccent, fontSize: 11),
                      ),
                    ),
                    TextButton(
                      onPressed: enabledCount == 0
                          ? null
                          : () => _agentApply(
                              _agentConfig.copyWith(enabledSkills: <String>{}),
                            ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 28),
                      ),
                      child: const Text(
                        'Disable all',
                        style: TextStyle(color: _kFgMuted, fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ),
              if (skills.isEmpty)
                const Padding(
                  padding: EdgeInsets.fromLTRB(12, 2, 12, 8),
                  child: Text(
                    'Choose or drop a .zip archive to add a Skill.',
                    style: TextStyle(
                      color: _kFgMuted,
                      fontSize: 11,
                      height: 1.4,
                    ),
                  ),
                )
              else
                for (final skill in skills)
                  _buildSkillRow(skill, isEnabled(skill.id), allIds),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                child: Text(
                  'ZIP must contain <id>/SKILL.md. You can also drop a ZIP '
                  'here. Shared skills: ~/.agents/skills.',
                  style: const TextStyle(
                    color: _kFgMuted,
                    fontSize: 10.5,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickSkillZip() async {
    final path = await FilePickerService.pickZipFile();
    if (path != null) await _importSkillZip(path);
  }

  Future<void> _importSkillZip(String path) async {
    if (_skillImporting) return;
    if (!path.toLowerCase().endsWith('.zip')) {
      _showSkillImportMessage('请选择 .zip 格式的 Skill 包。');
      return;
    }
    setState(() => _skillImporting = true);
    try {
      final result = await SkillArchiveImporter().importZip(path);
      await SkillService.init();
      LlmService.refreshSystemPrompt();
      if (!mounted) return;
      setState(() {});
      _showSkillImportMessage('已导入 Skill: ${result.skillId}');
    } on SkillArchiveImportException catch (error) {
      _showSkillImportMessage(error.message);
    } catch (_) {
      _showSkillImportMessage('导入 Skill 失败。');
    } finally {
      if (mounted) setState(() => _skillImporting = false);
    }
  }

  void _showSkillImportMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _buildSkillRow(Skill skill, bool enabled, Set<String> allIds) {
    final sourceLabel = switch (skill.source) {
      SkillSource.asset => 'built-in',
      SkillSource.bundled => 'dynamic',
      SkillSource.user => 'user',
      SkillSource.shared => 'shared',
    };
    return SwitchListTile(
      contentPadding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
      dense: true,
      value: enabled,
      activeThumbColor: _kAccent,
      // Wrap (not Row + ellipsis) so long skill ids are shown in full,
      // flowing onto a second line with the source badge when needed.
      title: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 2,
        children: [
          Text(
            skill.id,
            style: TextStyle(
              color: enabled ? _kFg : _kFgMuted,
              fontSize: 12.5,
              fontFamily: 'JetBrainsMono',
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: _kSurface,
              borderRadius: BorderRadius.circular(3),
              border: Border.all(color: _kDivider),
            ),
            child: Text(
              sourceLabel,
              style: const TextStyle(
                color: _kFgMuted,
                fontSize: 9,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.3,
              ),
            ),
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 2, bottom: 4),
        child: Text(
          skill.description,
          style: const TextStyle(color: _kFgMuted, fontSize: 11, height: 1.35),
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      onChanged: (v) => _toggleSkill(skill.id, v, allIds),
    );
  }

  /// Update [AgentConfig.enabledSkills] after the user toggles a switch.
  ///
  /// The trick: maintaining the "null = all enabled" sentinel.  If we
  /// always wrote the whitelist explicitly, then a SKILL the user
  /// installs LATER would default to disabled (no automatic visibility).
  /// So whenever the resulting set covers every installed skill, we
  /// collapse it back to null via `resetEnabledSkills: true`.
  void _toggleSkill(String id, bool enabled, Set<String> allIds) {
    final current = _agentConfig.enabledSkills ?? Set<String>.of(allIds);
    final next = Set<String>.of(current);
    if (enabled) {
      next.add(id);
    } else {
      next.remove(id);
    }
    final isFullSet = next.length == allIds.length && next.containsAll(allIds);
    _agentApply(
      _agentConfig.copyWith(
        enabledSkills: isFullSet ? null : next,
        resetEnabledSkills: isFullSet,
      ),
    );
  }

  Widget _buildAgentDisplaySection() {
    return _consoleSurface(
      child: SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
        dense: true,
        title: const Text(
          'Render replies as Markdown',
          style: TextStyle(color: _kFg, fontSize: 13),
        ),
        subtitle: const Text(
          'Bold, lists, headings, and code blocks. Re-parses on every streamed '
          'token, so very long replies (20 KB+) may briefly drop frames.',
          style: TextStyle(color: _kFgMuted, fontSize: 11, height: 1.3),
        ),
        value: _agentConfig.markdownEnabled,
        activeThumbColor: _kAccent,
        onChanged: (v) {
          _agentApply(_agentConfig.copyWith(markdownEnabled: v));
        },
      ),
    );
  }

  // ── Web search section ────────────────────────────────────────────────
  Widget _buildWebSearchSection() {
    final enabled = _agentConfig.webSearchEnabled;
    return _consoleSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 0,
            ),
            dense: true,
            title: const Text(
              'Enable web search (Brave)',
              style: TextStyle(color: _kFg, fontSize: 13),
            ),
            subtitle: const Text(
              'Lets the agent search the web via Brave Search. '
              'Get a free API key (2 000 queries/month) at '
              'api-dashboard.search.brave.com.',
              style: TextStyle(color: _kFgMuted, fontSize: 11, height: 1.3),
            ),
            value: enabled,
            activeThumbColor: _kAccent,
            onChanged: (v) =>
                _agentApply(_agentConfig.copyWith(webSearchEnabled: v)),
          ),
          if (enabled)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: _agentTextFieldRow(
                label: 'API Key',
                controller: _braveSearchKeyController,
                obscure: !_braveSearchKeyVisible,
                suffix: IconButton(
                  icon: Icon(
                    _braveSearchKeyVisible
                        ? Icons.visibility_off
                        : Icons.visibility,
                    size: 16,
                    color: _kFgMuted,
                  ),
                  onPressed: () => setState(() {
                    _braveSearchKeyVisible = !_braveSearchKeyVisible;
                  }),
                ),
                onChanged: (v) =>
                    ApiKeyStorage.store(AgentConfig.braveSearchKeyId, v.trim()),
              ),
            ),
        ],
      ),
    );
  }

  // ── File write section ────────────────────────────────────────────────
  Widget _buildFileWriteSection() {
    final enabled = _agentConfig.fileWriteEnabled;
    return _consoleSurface(
      child: SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
        dense: true,
        title: const Text(
          'Enable file write & edit',
          style: TextStyle(color: _kFg, fontSize: 13),
        ),
        subtitle: const Text(
          'Lets the agent propose full-file writes (`write_file`) and '
          'targeted search/replace edits (`edit_file`). Every proposal '
          'shows up as a chat card — a diff preview for edits, a '
          'content preview for writes — and requires you to click '
          'Apply before anything hits disk; auto-execute does NOT '
          'auto-write. Local writes use atomic temp+rename; SSH writes '
          'go through the active SFTP session.',
          style: TextStyle(color: _kFgMuted, fontSize: 11, height: 1.3),
        ),
        value: enabled,
        activeThumbColor: _kAccent,
        onChanged: (v) =>
            _agentApply(_agentConfig.copyWith(fileWriteEnabled: v)),
      ),
    );
  }

  // ── Planning section ──────────────────────────────────────────────────
  Widget _buildPlanSection() {
    return _consoleSurface(
      child: Column(
        children: [
          SwitchListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 0,
            ),
            dense: true,
            title: const Text(
              'Enable task checklist (`update_plan`)',
              style: TextStyle(color: _kFg, fontSize: 13),
            ),
            subtitle: const Text(
              'Lets the agent keep a step checklist for multi-step tasks. '
              'Shown in chat and updated in place.',
              style: TextStyle(color: _kFgMuted, fontSize: 11, height: 1.3),
            ),
            value: _agentConfig.planToolEnabled,
            activeThumbColor: _kAccent,
            onChanged: (v) =>
                _agentApply(_agentConfig.copyWith(planToolEnabled: v)),
          ),
          const Divider(height: 1, color: _kDivider),
          SwitchListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 0,
            ),
            dense: true,
            title: const Text(
              'Enable task working memory (`update_notes`)',
              style: TextStyle(color: _kFg, fontSize: 13),
            ),
            subtitle: const Text(
              'Stores per-task findings, ruled-out dead ends, and key files '
              'locally under ~/.ssterm/agent-notes/ and refreshes them after '
              'context compaction. Zero interruption on short tasks (<6 turns).',
              style: TextStyle(color: _kFgMuted, fontSize: 11, height: 1.3),
            ),
            value: _agentConfig.taskNotesEnabled,
            activeThumbColor: _kAccent,
            onChanged: (v) =>
                _agentApply(_agentConfig.copyWith(taskNotesEnabled: v)),
          ),
        ],
      ),
    );
  }

  Widget _buildDefaultProviderSection() {
    final enabledProviders = _agentConfig.providers
        .where((p) => p.enabled)
        .toList();
    final currentProvider = _agentConfig.current;
    final allModels = currentProvider?.models ?? <String>[];

    return _consoleSurface(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _settingsDropdown<String>(
              key: ValueKey('settings-default-provider-${currentProvider?.id}'),
              value: currentProvider?.id,
              label: 'Provider',
              hint: const Text('Enable a provider below'),
              items: enabledProviders.map((p) {
                return DropdownMenuItem(
                  value: p.id,
                  child: Text(
                    p.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                );
              }).toList(),
              onChanged: enabledProviders.isEmpty
                  ? null
                  : (v) {
                      if (v == null) return;
                      _agentApply(_agentConfig.copyWith(defaultProvider: v));
                    },
            ),
            if (currentProvider != null) ...[
              const SizedBox(height: 8),
              _settingsDropdown<String>(
                key: ValueKey('settings-default-model-${currentProvider.id}'),
                value:
                    _agentConfig.defaultModel != null &&
                        allModels.contains(_agentConfig.defaultModel)
                    ? _agentConfig.defaultModel
                    : null,
                label: 'Default Model',
                hint: Text(
                  allModels.isNotEmpty ? allModels.first : 'No models',
                  style: const TextStyle(color: _kFgMuted, fontSize: 13),
                ),
                items: allModels.map((m) {
                  return DropdownMenuItem(
                    value: m,
                    child: Tooltip(
                      message: m,
                      child: Text(
                        m,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  );
                }).toList(),
                onChanged: (v) {
                  if (v == null) return;
                  _agentApply(_agentConfig.copyWith(defaultModel: v));
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProviderCard(ProviderConfig provider) {
    final idx = _agentConfig.providers.indexOf(provider);
    final fgColor = provider.enabled ? _kFg : _kFgMuted;
    final apiKeyCtrl = _apiKeyControllers[provider.id]!;
    final baseUrlCtrl = _baseUrlControllers[provider.id]!;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _kSurface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: provider.enabled ? _kAccent.withValues(alpha: 0.3) : _kDivider,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(_providerIcon(provider.id), size: 16, color: _kAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  provider.displayName,
                  style: TextStyle(
                    color: fgColor,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_isCustomProvider(provider))
                IconButton(
                  key: Key('settings-provider-delete-${provider.id}'),
                  tooltip: 'Delete provider',
                  icon: const Icon(Icons.delete_outline, size: 16),
                  color: _kFgMuted,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _confirmDeleteProvider(provider),
                ),
              Switch(
                key: Key('settings-provider-enabled-${provider.id}'),
                value: provider.enabled,
                onChanged: (v) {
                  final next = _agentConfig.copyWith(
                    providers: List.of(_agentConfig.providers)
                      ..[idx] = provider.copyWith(enabled: v),
                  );
                  _agentApply(next);
                },
                activeThumbColor: _kAccent,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              provider.protocol.displayName,
              style: const TextStyle(color: _kFgMuted, fontSize: 10),
            ),
          ),
          if (provider.enabled) ...[
            const SizedBox(height: 10),
            // Local providers (Ollama et al.) have no auth wall — show a
            // gentle hint instead of an inert API-key textbox the user
            // would otherwise fill in for nothing.  See
            // `ProviderConfig.requiresApiKey`.
            if (provider.requiresApiKey)
              _agentTextFieldRow(
                label: 'API Key',
                controller: apiKeyCtrl,
                obscure: !(_apiKeyVisible[provider.id] ?? false),
                suffix: IconButton(
                  icon: Icon(
                    (_apiKeyVisible[provider.id] ?? false)
                        ? Icons.visibility_off
                        : Icons.visibility,
                    size: 16,
                    color: _kFgMuted,
                  ),
                  onPressed: () {
                    setState(() {
                      _apiKeyVisible[provider.id] =
                          !(_apiKeyVisible[provider.id] ?? false);
                    });
                  },
                ),
                onChanged: (v) => ApiKeyStorage.store(provider.id, v),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    const Icon(Icons.lock_open, size: 14, color: _kFgMuted),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'No API key required (local provider). '
                        'Set Base URL to point at your daemon.',
                        style: const TextStyle(color: _kFgMuted, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            _agentTextFieldRow(
              label: 'Base URL',
              controller: baseUrlCtrl,
              onChanged: (v) {
                final next = _agentConfig.copyWith(
                  providers: List.of(_agentConfig.providers)
                    ..[idx] = provider.copyWith(baseUrl: v),
                );
                _agentApply(next);
              },
            ),
            const SizedBox(height: 8),
            _buildModelSection(provider, idx),
            const SizedBox(height: 8),
            _buildProviderSpeedTest(provider),
          ],
        ],
      ),
    );
  }

  bool _isCustomProvider(ProviderConfig provider) =>
      !ProviderConfig.builtIns.any((b) => b.id == provider.id);

  Future<void> _confirmDeleteProvider(ProviderConfig provider) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete provider'),
        content: Text(
          'Delete "${provider.displayName}" and its saved API key?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await ApiKeyStorage.delete(provider.id);
    if (!mounted) return;
    _unregisterProvider(provider.id);
  }

  Widget _buildProviderSpeedTest(ProviderConfig provider) {
    final running = _providerSpeedTests.containsKey(provider.id);
    final selected = _providerSpeedModels[provider.id];
    final model = provider.models.contains(selected)
        ? selected
        : provider.models.firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (model != null)
              Container(
                key: Key('settings-provider-speed-selector-${provider.id}'),
                padding: const EdgeInsets.symmetric(vertical: 11),
                decoration: BoxDecoration(
                  color: _kSheetBg.withValues(alpha: .58),
                  border: Border.all(color: _kDivider),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: DropdownButtonHideUnderline(
                  child: ButtonTheme(
                    alignedDropdown: true,
                    child: DropdownButton<String>(
                      key: Key('settings-provider-speed-model-${provider.id}'),
                      value: model,
                      isDense: true,
                      dropdownColor: _kSurface,
                      borderRadius: BorderRadius.circular(10),
                      menuMaxHeight: 280,
                      icon: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 19,
                      ),
                      iconEnabledColor: _kAccent,
                      iconDisabledColor: _kFgMuted,
                      style: const TextStyle(color: _kFg, fontSize: 13),
                      // DropdownButton normally sizes its trigger to the
                      // longest menu option. Keep it aligned with the selected
                      // model instead; the popup follows the trigger width.
                      selectedItemBuilder: (context) => [
                        for (final _ in provider.models)
                          Text(
                            model,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                      items: [
                        for (final m in provider.models)
                          DropdownMenuItem(
                            value: m,
                            child: Tooltip(
                              message: m,
                              child: Text(
                                m,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                      ],
                      onChanged: running
                          ? null
                          : (value) => setState(() {
                              _providerSpeedModels[provider.id] = value!;
                              _providerSpeedLabels.remove(provider.id);
                            }),
                    ),
                  ),
                ),
              ),
            TextButton.icon(
              key: Key('settings-provider-speed-${provider.id}'),
              icon: Icon(running ? Icons.stop : Icons.speed, size: 16),
              label: Text(running ? 'Stop test' : 'Speed test'),
              onPressed: running
                  ? () => _providerSpeedTests[provider.id]?.cancel()
                  : model == null
                  ? null
                  : () => _testProviderSpeed(provider, model),
            ),
          ],
        ),
        Text(
          _providerSpeedLabels[provider.id] ??
              'Waits up to 30s for output, then samples for 5s. Average includes startup latency. May incur API charges.',
          key: Key('settings-provider-speed-result-${provider.id}'),
          style: const TextStyle(color: _kFgMuted, fontSize: 11),
        ),
      ],
    );
  }

  Future<void> _testProviderSpeed(ProviderConfig provider, String model) async {
    final test = ProviderSpeedTest();
    final session = AgentStreamClientSession();
    final config = _agentConfig.copyWith(
      defaultProvider: provider.id,
      defaultModel: model,
      webSearchEnabled: false,
      fileWriteEnabled: false,
      mcpEnabled: false,
      planToolEnabled: false,
      enabledSkills: {},
    );
    setState(() {
      _providerSpeedTests[provider.id] = test;
      _providerSpeedLabels[provider.id] =
          '$model · Waiting for output (up to ${test.startupTimeout.inSeconds}s), then sampling ${test.window.inSeconds}s…';
    });
    try {
      final result = await test.run(
        start: () => LlmService.chatStream(
          config: config,
          session: session,
          profile: const AgentRequestProfile(
            systemPromptOverride:
                'You are a text generation benchmark. Follow the prompt directly. Do not reason or call tools.',
            allowedNativeToolNames: {},
            maxOutputTokens: 4096,
          ),
          messages: [
            const AgentConversationItem.text(
              role: 'user',
              content:
                  'Write a long continuous English description of a forest, at least 2000 words. Begin immediately and keep writing without headings.',
            ),
          ],
        ).stream,
        abort: () => session.close(force: true),
      );
      if (!mounted) return;
      final first = result.firstToken;
      setState(() {
        _providerSpeedLabels[provider.id] = first == null
            ? '$model · No output within ${test.startupTimeout.inSeconds} seconds.'
            : '$model · ${result.exact ? '' : '≈ '}${result.tokensPerSecond.toStringAsFixed(1)} tokens/s'
                  ' · ${result.millisecondsPerToken.toStringAsFixed(1)} ms/token'
                  ' · First token ${(first.inMilliseconds / 1000).toStringAsFixed(2)}s'
                  ' · ${result.tokens} ${result.exact ? 'tokens' : 'estimated tokens'}'
                  ' / ${(result.elapsed.inMilliseconds / 1000).toStringAsFixed(2)}s';
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _providerSpeedLabels[provider.id] =
              '$model · Test stopped or failed. Check the API key, URL, and model.';
        });
      }
    } finally {
      session.close(force: true);
      if (mounted) setState(() => _providerSpeedTests.remove(provider.id));
    }
  }

  Widget _agentTextFieldRow({
    required String label,
    required TextEditingController controller,
    bool obscure = false,
    Widget? suffix,
    ValueChanged<String>? onChanged,
  }) {
    return Row(
      children: [
        SizedBox(
          width: 80,
          child: Text(
            label,
            style: const TextStyle(color: _kFgMuted, fontSize: 12),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: controller,
            obscureText: obscure,
            style: const TextStyle(color: _kFg, fontSize: 13),
            decoration: InputDecoration(
              filled: true,
              fillColor: const Color(0xFF161820),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 6,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
                borderSide: const BorderSide(color: _kDivider),
              ),
              suffixIcon: suffix,
              isDense: true,
            ),
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }

  Widget _buildModelSection(ProviderConfig provider, int idx) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(
          width: 80,
          child: Text(
            'Models',
            style: TextStyle(color: _kFgMuted, fontSize: 12),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final m in provider.models) _modelChip(m, provider, idx),
              _addModelChip(provider, idx),
            ],
          ),
        ),
      ],
    );
  }

  Widget _modelChip(String model, ProviderConfig provider, int idx) {
    return GestureDetector(
      key: Key('settings-model-chip-$model'),
      onTap: () => _showModelSettingsDialog(provider, idx, model),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: const Color(0xFF161820),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: _kDivider),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(model, style: const TextStyle(color: _kFg, fontSize: 11)),
            const SizedBox(width: 4),
            Text(
              _formatTokens(provider.modelContextWindows[model]),
              style: const TextStyle(color: _kFgMuted, fontSize: 11),
            ),
            const SizedBox(width: 4),
            GestureDetector(
              onTap: () {
                final nextModels = List<String>.of(provider.models)
                  ..remove(model);
                final next = _agentConfig.copyWith(
                  resetDefaultModel: _agentConfig.defaultModel == model,
                  providers: List.of(_agentConfig.providers)
                    ..[idx] = provider.copyWith(models: nextModels),
                );
                _agentApply(next);
              },
              child: Icon(Icons.close, size: 12, color: _kFgMuted),
            ),
          ],
        ),
      ),
    );
  }

  Widget _addModelChip(ProviderConfig provider, int idx) {
    return GestureDetector(
      onTap: () => _showAddModelDialog(provider, idx),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: _kAccent.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: _kAccent.withValues(alpha: 0.3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.add, size: 11, color: _kAccent),
            const SizedBox(width: 2),
            Text('Add', style: TextStyle(color: _kAccent, fontSize: 11)),
          ],
        ),
      ),
    );
  }

  Future<void> _showAddModelDialog(ProviderConfig provider, int idx) async {
    _modelAddController.clear();
    final name = await showDialog<String>(
      context: context,
      barrierColor: const Color(0x66000000),
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: _kSurface,
          title: const Text(
            'Add Model',
            style: TextStyle(color: _kFg, fontSize: 14),
          ),
          content: TextField(
            controller: _modelAddController,
            autofocus: true,
            style: const TextStyle(color: _kFg, fontSize: 13),
            decoration: const InputDecoration(
              hintText: 'e.g. gpt-4-turbo',
              hintStyle: TextStyle(color: _kFgMuted, fontSize: 13),
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel', style: TextStyle(color: _kFgMuted)),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(ctx, _modelAddController.text.trim()),
              child: const Text('Add', style: TextStyle(color: _kAccent)),
            ),
          ],
        );
      },
    );
    if (name == null || name.isEmpty) return;

    final nextModels = List<String>.of(provider.models)..add(name);
    final next = _agentConfig.copyWith(
      providers: List.of(_agentConfig.providers)
        ..[idx] = provider.copyWith(models: nextModels),
    );
    _agentApply(next);
  }

  Future<void> _showModelSettingsDialog(
    ProviderConfig provider,
    int idx,
    String model,
  ) async {
    await showDialog<void>(
      context: context,
      barrierColor: const Color(0x66000000),
      builder: (ctx) {
        return _ModelSettingsDialog(
          model: model,
          contextWindow: provider.modelContextWindows[model],
          maxOutputTokens: provider.modelMaxOutputTokens[model],
          onSave: (contextWindow, maxOutput) {
            final windows = Map<String, int>.of(provider.modelContextWindows);
            final maxOutputs = Map<String, int>.of(
              provider.modelMaxOutputTokens,
            );
            if (contextWindow == null) {
              windows.remove(model);
            } else {
              windows[model] = contextWindow;
            }
            if (maxOutput == null) {
              maxOutputs.remove(model);
            } else {
              maxOutputs[model] = maxOutput;
            }
            final next = _agentConfig.copyWith(
              providers: List.of(_agentConfig.providers)
                ..[idx] = provider.copyWith(
                  modelContextWindows: windows,
                  modelMaxOutputTokens: maxOutputs,
                ),
            );
            _agentApply(next);
          },
        );
      },
    );
  }

  // ── MCP section ─────────────────────────────────────────────────────

  Widget _buildMcpSection() {
    final enabled = _agentConfig.mcpEnabled;

    return KeyedSubtree(
      key: const Key('settings-mcp-section'),
      child: _consoleSurface(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                activeThumbColor: _kAccent,
                title: const Text(
                  'Enable MCP tools',
                  style: TextStyle(color: _kFg, fontSize: 13),
                ),
                subtitle: const Text(
                  'Allow the agent to discover and call tools from '
                  'configured MCP servers.',
                  style: TextStyle(color: _kFgMuted, fontSize: 11),
                ),
                value: enabled,
                onChanged: (v) =>
                    _agentApply(_agentConfig.copyWith(mcpEnabled: v)),
              ),
              if (!enabled)
                const Padding(
                  padding: EdgeInsets.only(left: 16, top: 4),
                  child: Text(
                    'Enable this switch to configure MCP servers.',
                    style: TextStyle(color: _kFgMuted, fontSize: 12),
                  ),
                ),
              if (enabled) ...[
                const SizedBox(height: 8),
                if (_agentConfig.mcpServers.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(
                      'No MCP servers configured. Add one to get started.',
                      style: TextStyle(color: _kFgMuted, fontSize: 12),
                    ),
                  ),
                for (var i = 0; i < _agentConfig.mcpServers.length; i++)
                  _buildMcpServerCard(i),
                const SizedBox(height: 8),
                Center(
                  child: TextButton.icon(
                    icon: const Icon(Icons.add, size: 18, color: _kAccent),
                    label: const Text(
                      'Add MCP Server',
                      style: TextStyle(color: _kAccent),
                    ),
                    onPressed: () => _showAddMcpServerDialog(),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMcpServerCard(int index) {
    final server = _agentConfig.mcpServers[index];
    final transportLabel = server.transport == McpTransportType.stdio
        ? 'stdio'
        : 'HTTP';
    final connected = McpService.isConnected(server.id);
    final checking = McpService.isChecking(server.id);
    final toolCount = McpService.toolCount(server.id);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: _consoleSurface(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    server.transport == McpTransportType.stdio
                        ? Icons.terminal
                        : Icons.language,
                    size: 16,
                    color: checking
                        ? _kAccent
                        : connected
                        ? Colors.green
                        : Colors.grey,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      server.displayName,
                      style: const TextStyle(
                        color: _kFg,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Text(
                    checking
                        ? '$transportLabel · checking'
                        : connected
                        ? '$transportLabel · $toolCount tools'
                        : '$transportLabel · offline',
                    style: TextStyle(
                      fontSize: 11,
                      color: checking
                          ? _kAccent
                          : connected
                          ? const Color(0xFF5DDBA0)
                          : _kFgMuted,
                    ),
                  ),
                  IconButton(
                    icon: checking
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 1.5),
                          )
                        : const Icon(Icons.refresh, size: 18),
                    onPressed: checking
                        ? null
                        : () => unawaited(McpService.checkServer(server.id)),
                  ),
                  Switch(
                    value: server.enabled,
                    activeThumbColor: _kAccent,
                    activeTrackColor: _kAccent.withValues(alpha: 0.45),
                    onChanged: (v) {
                      final updated = server.copyWith(enabled: v);
                      final servers = List<McpServerConfig>.of(
                        _agentConfig.mcpServers,
                      );
                      servers[index] = updated;
                      _agentApply(_agentConfig.copyWith(mcpServers: servers));
                      if (v) {
                        unawaited(
                          McpService.connect(updated).then((_) {
                            if (mounted) setState(() {});
                          }),
                        );
                      } else {
                        unawaited(
                          McpService.disconnect(server.id).then((_) {
                            if (mounted) setState(() {});
                          }),
                        );
                      }
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, size: 18),
                    onPressed: () {
                      unawaited(McpService.disconnect(server.id));
                      unawaited(McpSecretStorage.deleteSecretsFor(server));
                      final servers = List<McpServerConfig>.of(
                        _agentConfig.mcpServers,
                      );
                      servers.removeAt(index);
                      _agentApply(_agentConfig.copyWith(mcpServers: servers));
                    },
                  ),
                ],
              ),
              if (connected) ...[
                const SizedBox(height: 4),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    Text(
                      '$toolCount tool${toolCount == 1 ? "" : "s"} available',
                      style: TextStyle(fontSize: 11, color: _kFgMuted),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _showAddMcpServerDialog() {
    showDialog(
      context: context,
      builder: (ctx) => _McpServerDialog(
        onSave: (config) {
          unawaited(
            McpSecretStorage.storeSecretsFor(config).then((_) {
              if (!mounted) return;
              final servers = List<McpServerConfig>.of(_agentConfig.mcpServers);
              servers.add(config);
              _agentApply(_agentConfig.copyWith(mcpServers: servers));
              // Connect in the background — setState after completion so
              // the card refreshes to show connection status + tool count.
              unawaited(
                McpService.connect(config).then((_) {
                  if (mounted) setState(() {});
                }),
              );
            }),
          );
        },
      ),
    );
  }
}

/// Provider-glyph picker for the Agent tab's "Providers" header — kept
/// as a top-level helper because extension methods cannot be `static`.
IconData _providerIcon(String id) {
  switch (id) {
    case 'chatgpt':
      return Icons.psychology;
    case 'claude':
      return Icons.auto_awesome;
    case 'gemini':
      return Icons.flutter_dash;
    case 'deepseek':
      return Icons.explore;
    case 'ollama':
      return Icons.pets;
    default:
      return Icons.smart_toy;
  }
}

/// Renders a token count compactly for model chips, in the same binary
/// units the token sizes themselves use: 131072 → "128K", 1048576 → "1M",
/// 32768 → "32K", 128000 → "125K".  Unset / non-positive values render
/// "—", which means the runtime 32K fallback window applies.
String _formatTokens(int? v) {
  if (v == null || v <= 0) return '—';
  if (v >= 1048576) {
    return v % 1048576 == 0
        ? '${v ~/ 1048576}M'
        : '${(v / 1048576).toStringAsFixed(1)}M';
  }
  if (v >= 1024) {
    return v % 1024 == 0
        ? '${v ~/ 1024}K'
        : '${(v / 1024).toStringAsFixed(1)}K';
  }
  return '$v';
}

/// Per-model token settings dialog: context window + max output.
/// Empty / non-positive fields remove the entry so the runtime fallback
/// (32K context, 32768 output) applies.
class _ModelSettingsDialog extends StatefulWidget {
  const _ModelSettingsDialog({
    required this.model,
    required this.contextWindow,
    required this.maxOutputTokens,
    required this.onSave,
  });

  final String model;
  final int? contextWindow;
  final int? maxOutputTokens;
  final void Function(int? contextWindow, int? maxOutput) onSave;

  @override
  State<_ModelSettingsDialog> createState() => _ModelSettingsDialogState();
}

class _ModelSettingsDialogState extends State<_ModelSettingsDialog> {
  late final _ctxCtrl = TextEditingController(
    text: widget.contextWindow?.toString() ?? '',
  );
  late final _maxCtrl = TextEditingController(
    text: widget.maxOutputTokens?.toString() ?? '',
  );

  @override
  void dispose() {
    _ctxCtrl.dispose();
    _maxCtrl.dispose();
    super.dispose();
  }

  int? _parseTokens(String s) {
    final v = int.tryParse(s.trim());
    if (v == null || v <= 0) return null;
    return v;
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: _kSurface,
      title: Text(
        widget.model,
        style: const TextStyle(color: _kFg, fontSize: 14),
      ),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const Key('settings-model-ctx-field'),
              controller: _ctxCtrl,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              style: const TextStyle(color: _kFg, fontSize: 13),
              decoration: const InputDecoration(
                labelText: '上下文窗口 (tokens)',
                labelStyle: TextStyle(color: _kFgMuted, fontSize: 13),
                hintText: '留空使用 32K 回退',
                hintStyle: TextStyle(color: _kFgMuted, fontSize: 13),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('settings-model-max-field'),
              controller: _maxCtrl,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              style: const TextStyle(color: _kFg, fontSize: 13),
              decoration: const InputDecoration(
                labelText: '最大输出 (tokens)',
                labelStyle: TextStyle(color: _kFgMuted, fontSize: 13),
                hintText: '留空使用 32K 回退',
                hintStyle: TextStyle(color: _kFgMuted, fontSize: 13),
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel', style: TextStyle(color: _kFgMuted)),
        ),
        FilledButton(
          onPressed: () {
            widget.onSave(
              _parseTokens(_ctxCtrl.text),
              _parseTokens(_maxCtrl.text),
            );
            Navigator.pop(context);
          },
          child: const Text('Save', style: TextStyle(color: _kAccent)),
        ),
      ],
    );
  }
}

/// Simple dialog for adding an MCP server.
class _McpServerDialog extends StatefulWidget {
  final void Function(McpServerConfig) onSave;
  const _McpServerDialog({required this.onSave});

  @override
  State<_McpServerDialog> createState() => _McpServerDialogState();
}

class _McpServerDialogState extends State<_McpServerDialog> {
  final _nameCtrl = TextEditingController();
  final _cmdCtrl = TextEditingController();
  final _argsCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  McpTransportType _transport = McpTransportType.stdio;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _cmdCtrl.dispose();
    _argsCtrl.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add MCP Server'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. github, filesystem',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            _settingsDropdown<McpTransportType>(
              value: _transport,
              label: 'Transport',
              items: const [
                DropdownMenuItem(
                  value: McpTransportType.stdio,
                  child: Text('stdio (subprocess)'),
                ),
                DropdownMenuItem(
                  value: McpTransportType.streamableHttp,
                  child: Text('Streamable HTTP'),
                ),
              ],
              onChanged: (v) {
                if (v != null) setState(() => _transport = v);
              },
            ),
            const SizedBox(height: 12),
            if (_transport == McpTransportType.stdio) ...[
              TextField(
                controller: _cmdCtrl,
                decoration: const InputDecoration(
                  labelText: 'Command',
                  hintText: 'npx or uvx',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _argsCtrl,
                decoration: const InputDecoration(
                  labelText: 'Arguments',
                  hintText: '-y @scope/server-name',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
            if (_transport == McpTransportType.streamableHttp)
              TextField(
                controller: _urlCtrl,
                decoration: const InputDecoration(
                  labelText: 'URL',
                  hintText: 'http://localhost:3000/mcp',
                  border: OutlineInputBorder(),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            final name = _nameCtrl.text.trim();
            if (name.isEmpty) return;
            final args = _argsCtrl.text
                .trim()
                .split(RegExp(r'\s+'))
                .where((s) => s.isNotEmpty)
                .toList();
            widget.onSave(
              McpServerConfig(
                id: name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]'), '-'),
                displayName: name,
                enabled: true,
                transport: _transport,
                command: _transport == McpTransportType.stdio
                    ? _cmdCtrl.text.trim()
                    : null,
                args: args,
                url: _transport == McpTransportType.streamableHttp
                    ? _urlCtrl.text.trim()
                    : null,
              ),
            );
            Navigator.of(context).pop();
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
