import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:xterm/xterm.dart';

import '../../dialogs/connect_dialog.dart' show showEditHostDialog;
import '../../services/api_key_storage.dart';
import '../../services/command_safety.dart';
import '../../services/command_risk.dart';
import '../../services/file_picker_service.dart';
import '../../services/llm_service.dart';
import '../../services/agent_stream_client_session.dart';
import '../../services/agent_tool_contract.dart';
import '../../services/provider_speed_test.dart';
import '../../widgets/frosted_glass.dart';
import '../../models/agent_config.dart';
import '../../models/command.dart';
import '../../models/commands_store.dart';
import '../../models/mcp_server_config.dart';
import '../../models/skill.dart';
import '../../models/ssh_host.dart';
import '../../models/terminal_settings.dart';
import '../../models/terminal_theme_presets.dart';
import '../../services/mcp_secret_storage.dart';
import '../../services/mcp_service.dart';
import '../../services/shell_integration_manager.dart';
import '../../services/skill_service.dart';
import '../../services/skill_archive_importer.dart';
import '../../services/wallpaper_storage.dart';
import '../../widgets/terminal_preview.dart';
import '../../widgets/wallpaper_background.dart';
import 'settings_dialogs.dart';
import 'settings_console_shell.dart';

part 'settings_sheet_agent.dart';
part 'settings_sheet_commands.dart';
part 'settings_sheet_safety.dart';
part 'settings_sheet_shell_integration.dart';

const _kSheetBg = Color(0xFF0B0F16);
const _kDivider = Color(0xFF283545);
const _kSurface = Color(0xFF121A26); // dropdown / button backgrounds
const _kFg = Color(0xFFE4EDF8);
const _kFgMuted = Color(0xFF8797AD);
const _kAccent = Color(0xFF56C8FF);

/// One visual treatment for every selector in the settings page and its dialogs.
Widget _settingsDropdown<T>({
  Key? key,
  T? value,
  String? label,
  Widget? hint,
  required List<DropdownMenuItem<T>> items,
  required ValueChanged<T?>? onChanged,
}) {
  return Align(
    alignment: Alignment.centerLeft,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 280),
      child: IntrinsicWidth(
        child: ButtonTheme(
          alignedDropdown: true,
          child: DropdownButtonFormField<T>(
            key: key,
            initialValue: value,
            isExpanded: true,
            dropdownColor: _kSurface,
            borderRadius: BorderRadius.circular(10),
            menuMaxHeight: 280,
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 19),
            iconEnabledColor: _kAccent,
            iconDisabledColor: _kFgMuted,
            style: const TextStyle(color: _kFg, fontSize: 13),
            decoration: InputDecoration(
              labelText: label,
              floatingLabelBehavior: FloatingLabelBehavior.always,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 12,
              ),
            ),
            hint: hint,
            items: items,
            onChanged: onChanged,
          ),
        ),
      ),
    ),
  );
}

/// 设置页状态入口，协调终端外观、连接、Agent、安全和 Shell 集成等分区，
/// 并将修改写回应用配置或各自服务。
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.settings,
    required this.onChanged,
    this.savedHosts = const [],
    this.onSaveHost,
    this.onDeleteHost,
    this.agent,
    this.onAgentChanged,
  });

  final TerminalSettings settings;
  final ValueChanged<TerminalSettings> onChanged;
  final List<SshHost> savedHosts;
  final void Function(SshHost? original, SshHost updated)? onSaveHost;
  final ValueChanged<SshHost>? onDeleteHost;
  final AgentConfig? agent;
  final ValueChanged<AgentConfig>? onAgentChanged;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage>
    with SingleTickerProviderStateMixin {
  late TerminalSettings _s;
  late AgentConfig _agentConfig;
  late TabController _tabController;
  PackageInfo? _packageInfo;
  List<Command> _commands = const [];
  final _providerSpeedTests = <String, ProviderSpeedTest>{};
  final _providerSpeedLabels = <String, String>{};
  final _providerSpeedModels = <String, String>{};
  bool _skillImporting = false;
  bool _skillDragOver = false;
  List<ShellIntegrationTarget> _shellIntegrationTargets = const [];
  bool _shellIntegrationLoading = false;
  StreamSubscription<ShellIntegrationTarget>? _shellIntegrationSubscription;
  StreamSubscription<McpServiceEvent>? _mcpStatusSubscription;

  final _apiKeyControllers = <String, TextEditingController>{};
  final _apiKeyVisible = <String, bool>{};
  final _baseUrlControllers = <String, TextEditingController>{};
  final _modelAddController = TextEditingController();

  // Web-search (Brave) state.  Kept as a standalone controller — not in
  // the per-LLM-provider `_apiKeyControllers` map — because the search
  // key has no associated ProviderConfig and the UI section is rendered
  // independently from the Providers list.
  final _braveSearchKeyController = TextEditingController();
  bool _braveSearchKeyVisible = false;

  // ── Safety tab state ───────────────────────────────────────────────────
  //
  // Persistent [TextEditingController]s for custom-rule label/pattern
  // fields, keyed by [CustomDangerPattern.id].  Stored on the state (not
  // rebuilt every frame) so the user's caret position survives setState
  // cycles triggered by editing other rows.
  //
  // Created lazily on first access in [_dangerLabelCtrl] /
  // [_dangerPatternCtrl] and removed when the corresponding rule is
  // deleted.  Disposed wholesale in [dispose].
  final _dangerLabelControllers = <String, TextEditingController>{};
  final _dangerPatternControllers = <String, TextEditingController>{};

  @override
  void initState() {
    super.initState();
    _s = widget.settings.copyWith();
    _agentConfig = widget.agent ?? AgentConfig();
    _tabController = TabController(length: 11, vsync: this);
    _tabController.addListener(_handleSettingsTabChanged);
    _loadPackageInfo();
    _loadCommands();
    _initAgentControllers();
    _mcpStatusSubscription = McpService.events.listen((_) {
      if (mounted) setState(() {});
    });
  }

  void _initAgentControllers() {
    for (final p in _agentConfig.providers) {
      _apiKeyControllers[p.id] = TextEditingController();
      _baseUrlControllers[p.id] = TextEditingController(text: p.baseUrl ?? '');
      _apiKeyVisible[p.id] = false;
      _loadApiKey(p.id);
    }
    _loadBraveSearchKey();
  }

  void _handleSettingsTabChanged() {
    if (_tabController.index == 9 &&
        _shellIntegrationTargets.isEmpty &&
        !_shellIntegrationLoading) {
      unawaited(_loadShellIntegrations());
    }
  }

  Future<void> _loadApiKey(String id) async {
    final key = await ApiKeyStorage.load(id);
    if (!mounted) return;
    _apiKeyControllers[id]?.text = key ?? '';
  }

  Future<void> _loadBraveSearchKey() async {
    final key = await ApiKeyStorage.load(AgentConfig.braveSearchKeyId);
    if (!mounted) return;
    _braveSearchKeyController.text = key ?? '';
  }

  void _agentApply(AgentConfig next) {
    setState(() => _agentConfig = next);
    widget.onAgentChanged?.call(next);
  }

  void _registerProvider(ProviderConfig provider) {
    _apiKeyControllers[provider.id] = TextEditingController();
    _baseUrlControllers[provider.id] = TextEditingController(
      text: provider.baseUrl ?? '',
    );
    _apiKeyVisible[provider.id] = false;
    _agentApply(
      _agentConfig.copyWith(providers: [..._agentConfig.providers, provider]),
    );
  }

  void _unregisterProvider(String id) {
    _apiKeyControllers.remove(id)?.dispose();
    _baseUrlControllers.remove(id)?.dispose();
    _apiKeyVisible.remove(id);
    _providerSpeedTests.remove(id)?.cancel();
    _providerSpeedLabels.remove(id);
    _providerSpeedModels.remove(id);
    final next = _agentConfig.copyWith(
      providers: _agentConfig.providers.where((p) => p.id != id).toList(),
    );
    if (next.defaultProvider == id) {
      next.defaultProvider = null;
      next.defaultModel = null;
    }
    _agentApply(next);
  }

  Future<void> _loadCommands() async {
    final cmds = await CommandsStore.load();
    if (!mounted) return;
    setState(() => _commands = cmds);
  }

  Future<void> _saveCommands() async {
    await CommandsStore.save(_commands);
  }

  Future<void> _loadPackageInfo() async {
    final info = await PackageInfo.fromPlatform();
    if (!mounted) return;
    setState(() => _packageInfo = info);
  }

  @override
  void dispose() {
    for (final test in _providerSpeedTests.values) {
      test.cancel();
    }
    _shellIntegrationSubscription?.cancel();
    _mcpStatusSubscription?.cancel();
    _tabController.dispose();
    for (final c in _apiKeyControllers.values) {
      c.dispose();
    }
    for (final c in _baseUrlControllers.values) {
      c.dispose();
    }
    for (final c in _dangerLabelControllers.values) {
      c.dispose();
    }
    for (final c in _dangerPatternControllers.values) {
      c.dispose();
    }
    _modelAddController.dispose();
    _braveSearchKeyController.dispose();
    super.dispose();
  }

  void _apply(TerminalSettings next) {
    setState(() => _s = next);
    widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    const destinations = [
      SettingsConsoleDestination(
        label: 'Appearance',
        icon: Icons.palette_outlined,
        description: 'Theme, colors, and wallpaper',
      ),
      SettingsConsoleDestination(
        label: 'Font',
        icon: Icons.text_fields,
        description: 'Typeface, size, and character width',
      ),
      SettingsConsoleDestination(
        label: 'Cursor',
        icon: Icons.edit_outlined,
        description: 'Shape and blink behavior',
      ),
      SettingsConsoleDestination(
        label: 'SSH',
        icon: Icons.dns_outlined,
        description: 'Saved connection profiles',
      ),
      SettingsConsoleDestination(
        label: 'Commands',
        icon: Icons.terminal_outlined,
        description: 'Reusable terminal commands',
      ),
      SettingsConsoleDestination(
        label: 'Agent',
        icon: Icons.smart_toy_outlined,
        description: 'Models, tools, and providers',
      ),
      SettingsConsoleDestination(
        label: 'Skills',
        icon: Icons.extension_outlined,
        description: 'Agent capabilities and imports',
      ),
      SettingsConsoleDestination(
        label: 'MCP',
        icon: Icons.hub_outlined,
        description: 'External tool servers',
      ),
      SettingsConsoleDestination(
        label: 'Safety',
        icon: Icons.shield_outlined,
        description: 'Command confirmation rules',
      ),
      SettingsConsoleDestination(
        label: 'Shell Integration',
        icon: Icons.sync_alt_outlined,
        description: 'Working-directory synchronization',
      ),
      SettingsConsoleDestination(
        label: 'About',
        icon: Icons.info_outline,
        description: 'Application and build information',
      ),
    ];

    final tabBar = TabBar(
      key: const Key('settings-tab-strip'),
      controller: _tabController,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelColor: _kFg,
      unselectedLabelColor: _kFgMuted,
      indicatorColor: _kAccent,
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: _kDivider,
      labelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
      unselectedLabelStyle: const TextStyle(fontSize: 12),
      tabs: const [
        Tab(text: 'Appearance'),
        Tab(text: 'Font'),
        Tab(text: 'Cursor'),
        Tab(text: 'SSH'),
        Tab(text: 'Commands'),
        Tab(text: 'Agent'),
        Tab(text: 'Skills'),
        Tab(text: 'MCP'),
        Tab(text: 'Safety'),
        Tab(text: 'Shell Integration'),
        Tab(text: 'About'),
      ],
    );

    final tabViews = [
      _buildAppearanceTab(),
      _buildFontTab(),
      _buildCursorTab(),
      _buildSshTab(),
      _buildCommandsTab(),
      _buildAgentTab(),
      _buildSkillsTab(),
      _buildMcpTab(),
      _buildSafetyTab(),
      _buildShellIntegrationTab(),
      _buildAboutTab(),
    ];

    final baseTheme = Theme.of(context);
    return Theme(
      data: baseTheme.copyWith(
        scaffoldBackgroundColor: _kSheetBg,
        dividerColor: _kDivider,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        inputDecorationTheme: InputDecorationTheme(
          isDense: true,
          filled: true,
          fillColor: _kSheetBg.withValues(alpha: .58),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 11,
          ),
          labelStyle: const TextStyle(color: _kFgMuted, fontSize: 12),
          hintStyle: const TextStyle(color: _kFgMuted, fontSize: 12),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(7),
            borderSide: const BorderSide(color: _kDivider),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(7),
            borderSide: const BorderSide(color: _kAccent),
          ),
        ),
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith(
            (states) =>
                states.contains(WidgetState.selected) ? _kAccent : _kFgMuted,
          ),
          trackColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? _kAccent.withValues(alpha: .32)
                : _kDivider,
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: _kAccent,
            textStyle: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(7),
            ),
          ),
        ),
        iconButtonTheme: IconButtonThemeData(
          style: IconButton.styleFrom(
            foregroundColor: _kFgMuted,
            hoverColor: _kAccent.withValues(alpha: .08),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(7),
            ),
          ),
        ),
        listTileTheme: const ListTileThemeData(
          textColor: _kFg,
          iconColor: _kFgMuted,
          minVerticalPadding: 10,
        ),
      ),
      child: Material(
        color: _kSheetBg,
        child: SettingsConsoleShell(
          controller: _tabController,
          destinations: destinations,
          tabBar: tabBar,
          tabViews: tabViews,
        ),
      ),
    );
  }

  // ── Appearance tab: theme preset, custom colors, wallpaper ─────────────────

  Widget _buildAppearanceTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
      children: [
        KeyedSubtree(
          key: const Key('settings-appearance-preview'),
          child: _consoleSurface(
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'LIVE TERMINAL PREVIEW',
                    style: TextStyle(
                      color: _kFgMuted,
                      fontFamily: 'JetBrainsMono',
                      fontSize: 9,
                      fontWeight: FontWeight.w600,
                      letterSpacing: .8,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TerminalPreview(settings: _s),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 18),
        _sectionTitle('Terminal theme'),
        _consoleSurface(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: _presetChips(),
          ),
        ),
        const SizedBox(height: 16),
        _sectionTitle('Colors'),
        _consoleSurface(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Column(
              children: [
                _colorRow(
                  'Foreground',
                  'foreground',
                  _s.resolveTheme().foreground,
                ),
                _colorRow(
                  'Background',
                  'background',
                  _s.resolveTheme().background,
                ),
                _colorRow('Cursor', 'cursor', _s.resolveTheme().cursor),
                _colorRow(
                  'Selection',
                  'selection',
                  _s.resolveTheme().selection,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        _sectionTitle('Links'),
        _consoleSurface(child: _linkSection()),
        const SizedBox(height: 16),
        _sectionTitle('Wallpaper'),
        _consoleSurface(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: _wallpaperSection(),
          ),
        ),
      ],
    );
  }

  // ── Font tab: family, size, line-height, weight ─────────────────────────────

  Widget _buildFontTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionTitle('Family'),
        _fontDropdown(),
        const SizedBox(height: 4),
        Text(
          'Bundled fonts ship with the app and render the same on every '
          'machine; system fonts depend on your OS having them installed.',
          style: const TextStyle(color: _kFgMuted, fontSize: 11),
        ),
        const SizedBox(height: 12),
        _sectionTitle('CJK / 中文'),
        _controlLabel(
          'Fallback for Chinese and other wide characters',
          hint:
              'English/code uses JetBrains Mono; '
              '中文 uses this font (e.g. Microsoft YaHei UI)',
        ),
        const SizedBox(height: 6),
        _cjkFontDropdown(),
        const SizedBox(height: 12),
        _sectionTitle('Size & Spacing'),
        _slider(
          label: 'Size',
          value: _s.fontSize,
          min: 10,
          max: 22,
          divisions: 24,
          display: _s.fontSize.toStringAsFixed(1),
          onChanged: (v) => setState(() {
            _s = _s.copyWith(fontSize: double.parse(v.toStringAsFixed(1)));
          }),
          onChangeEnd: (_) => _apply(_s),
        ),
        _slider(
          label: 'Line height',
          hint: 'Vertical spacing between lines',
          value: _s.lineHeight,
          min: 1.0,
          max: 1.5,
          divisions: 10,
          display: _s.lineHeight.toStringAsFixed(2),
          onChanged: (v) => setState(() => _s = _s.copyWith(lineHeight: v)),
          onChangeEnd: (_) => _apply(_s),
        ),
        const SizedBox(height: 12),
        _sectionTitle('Weight'),
        _fontWeightChips(),
        const SizedBox(height: 12),
        _sectionTitle('Width & Compatibility'),
        const SizedBox(height: 6),
        _controlLabel(
          'Cell-width model',
          hint:
              'Modern matches iTerm2: emoji occupy two cells and VS16/VS15 '
              'presentation selectors are honored. Legacy uses the old '
              'Unicode 11 table for full-screen apps laid out against it. '
              'Applies to new output.',
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text(
            'Modern widths (Unicode 16 + emoji)',
            style: TextStyle(color: _kFg, fontSize: 13),
          ),
          value: _s.widthProfile != 'legacy',
          onChanged: (v) =>
              _apply(_s.copyWith(widthProfile: v ? 'modern' : 'legacy')),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text(
            'Ambiguous characters are double-width',
            style: TextStyle(color: _kFg, fontSize: 13),
          ),
          subtitle: const Text(
            '±, ※, some box glyphs take two cells (CJK-locale convention)',
            style: TextStyle(color: _kFgMuted, fontSize: 11),
          ),
          value: _s.ambiguousDoubleWidth,
          onChanged: (v) => _apply(_s.copyWith(ambiguousDoubleWidth: v)),
        ),
      ],
    );
  }

  Widget _linkSection() {
    final touch = terminalLinksOpenOnTap;
    final key = defaultTargetPlatform == TargetPlatform.macOS ? '⌘' : 'Ctrl';
    Widget toggle({
      required String title,
      required String hint,
      required bool value,
      required ValueChanged<bool> onChanged,
    }) => SwitchListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
      title: Text(title, style: const TextStyle(color: _kFg, fontSize: 13)),
      subtitle: Text(
        hint,
        style: const TextStyle(color: _kFgMuted, fontSize: 11),
      ),
      value: value,
      onChanged: onChanged,
    );

    return Column(
      children: [
        toggle(
          title: 'Detect web links',
          hint: touch
              ? 'Tap a link in the terminal to open or copy it'
              : '$key+Click a link in the terminal to open it',
          value: _s.detectLinks,
          onChanged: (v) => _apply(_s.copyWith(detectLinks: v)),
        ),
        if (_s.detectLinks && !touch)
          toggle(
            title: 'Underline links only on hover',
            hint: 'Otherwise every link is underlined',
            value: _s.linkUnderlineOnHoverOnly,
            onChanged: (v) => _apply(_s.copyWith(linkUnderlineOnHoverOnly: v)),
          ),
      ],
    );
  }

  // ── Cursor tab: shape, blink ────────────────────────────────────────────────

  Widget _buildCursorTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionTitle('Shape'),
        const SizedBox(height: 6),
        _cursorShapeChips(),
        const SizedBox(height: 16),
        _sectionTitle('Blink'),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text(
            'Enable blinking',
            style: TextStyle(color: _kFg, fontSize: 13),
          ),
          value: _s.cursorBlink,
          onChanged: (v) => _apply(_s.copyWith(cursorBlink: v)),
        ),
        if (_s.cursorBlink)
          _slider(
            label: 'Speed',
            value: _blinkSpeedIndex.toDouble(),
            min: 0,
            max: 2,
            divisions: 2,
            display: _blinkSpeedLabel,
            onChanged: (v) => _apply(
              _s.copyWith(cursorBlinkPeriodMs: _periodFromIndex(v.round())),
            ),
          ),
      ],
    );
  }

  // ── Blink helpers ───────────────────────────────────────────────────────────

  int get _blinkSpeedIndex => switch (_s.cursorBlinkPeriodMs) {
    <= 400 => 0,
    >= 700 => 2,
    _ => 1,
  };

  String get _blinkSpeedLabel => switch (_blinkSpeedIndex) {
    0 => 'Fast',
    2 => 'Slow',
    _ => 'Normal',
  };

  int _periodFromIndex(int i) => switch (i) {
    0 => 400,
    2 => 800,
    _ => 530,
  };

  // Commands tab lives in `settings_sheet_commands.dart` (part).

  // Agent tab lives in `settings_sheet_agent.dart` (part).

  // Safety tab lives in `settings_sheet_safety.dart` (part).

  // ── About tab ─────────────────────────────────────────────────────────────

  Widget _buildAboutTab() {
    final info = _packageInfo;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        _sectionTitle('Application'),
        const SizedBox(height: 4),
        Text(
          'SSTerm',
          style: const TextStyle(
            color: _kFg,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 12),
        _sectionTitle('Version'),
        if (info == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2, color: _kAccent),
            ),
          )
        else ...[
          Text(
            info.version,
            style: const TextStyle(
              color: _kFg,
              fontSize: 15,
              fontFamily: 'JetBrainsMono',
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Build ${info.buildNumber}',
            style: const TextStyle(color: _kFgMuted, fontSize: 12),
          ),
        ],
      ],
    );
  }

  // ── SSH tab ─────────────────────────────────────────────────────────────────

  Widget _buildSshTab() {
    final hosts = widget.savedHosts;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        Row(
          children: [
            Expanded(child: _sectionTitle('Saved Hosts')),
            TextButton.icon(
              onPressed: _addHost,
              icon: const Icon(Icons.add, size: 14, color: _kAccent),
              label: const Text(
                'Add',
                style: TextStyle(color: _kAccent, fontSize: 12),
              ),
            ),
          ],
        ),
        if (hosts.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                'No saved SSH configurations',
                style: TextStyle(color: _kFgMuted, fontSize: 13),
              ),
            ),
          )
        else
          for (final host in hosts) _buildHostTile(host),
      ],
    );
  }

  Widget _buildHostTile(SshHost host) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: _kSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: const BorderSide(color: _kDivider),
        ),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
          leading: const Icon(Icons.lock_outline, color: _kFgMuted, size: 18),
          title: Text(
            host.alias,
            style: const TextStyle(color: _kFg, fontSize: 13),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            host.displayInfo,
            style: const TextStyle(color: _kFgMuted, fontSize: 11),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                icon: const Icon(
                  Icons.edit_outlined,
                  size: 15,
                  color: _kFgMuted,
                ),
                onPressed: () => _editHost(host),
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: const EdgeInsets.all(6),
              ),
              IconButton(
                icon: const Icon(
                  Icons.delete_outline,
                  size: 15,
                  color: _kFgMuted,
                ),
                onPressed: () => _confirmDeleteHost(host),
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: const EdgeInsets.all(6),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _editHost(SshHost host) async {
    final updated = await showEditHostDialog(context, host: host);
    if (updated != null) widget.onSaveHost?.call(host, updated);
  }

  Future<void> _addHost() async {
    final newHost = await showEditHostDialog(context);
    if (newHost != null) widget.onSaveHost?.call(null, newHost);
  }

  Future<void> _confirmDeleteHost(SshHost host) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        child: SizedBox(
          width: 320,
          child: PopupSurface(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Delete Configuration',
                    style: TextStyle(
                      color: _kFg,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Delete "${host.alias}"?',
                    style: const TextStyle(color: _kFgMuted, fontSize: 13),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text(
                          'Cancel',
                          style: TextStyle(color: _kFgMuted),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text(
                          'Delete',
                          style: TextStyle(color: Color(0xFFFF6E67)),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (ok == true) widget.onDeleteHost?.call(host);
  }

  // ── Shared section widget helpers ───────────────────────────────────────────

  Widget _sectionTitle(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8, top: 4),
    child: Row(
      children: [
        Container(
          width: 3,
          height: 12,
          decoration: BoxDecoration(
            color: _kAccent,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 7),
        Text(
          text.toUpperCase(),
          style: const TextStyle(
            color: _kFgMuted,
            fontFamily: 'JetBrainsMono',
            fontSize: 10,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.8,
          ),
        ),
      ],
    ),
  );

  Widget _consoleSurface({required Widget child}) => Material(
    color: _kSurface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(10),
      side: const BorderSide(color: _kDivider),
    ),
    clipBehavior: Clip.antiAlias,
    child: child,
  );

  Widget _presetChips() {
    final ids = [...TerminalThemePresets.all.keys, 'custom'];
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final id in ids)
          ChoiceChip(
            label: Text(
              TerminalThemePresets.labelFor(id),
              style: TextStyle(
                fontSize: 12,
                color: _s.themePresetId == id ? Colors.white : _kFg,
              ),
            ),
            selected: _s.themePresetId == id,
            selectedColor: _kAccent,
            backgroundColor: _kSurface,
            side: const BorderSide(color: _kDivider),
            onSelected: (_) {
              final next = _s.copyWith();
              next.applyPreset(id);
              _apply(next);
            },
          ),
      ],
    );
  }

  Widget _colorRow(String label, String key, Color color) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Text(label, style: const TextStyle(color: _kFg, fontSize: 13)),
      trailing: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: color,
          border: Border.all(color: _kDivider),
          borderRadius: BorderRadius.circular(4),
        ),
      ),
      onTap: () async {
        final picked = await showDialog<Color>(
          context: context,
          builder: (ctx) => ColorPickerDialog(initial: color),
        );
        if (picked != null) {
          final next = _s.copyWith();
          next.setCustomColor(key, picked);
          _apply(next);
        }
      },
    );
  }

  Future<void> _pickWallpaper() async {
    final path = await FilePickerService.pickImageFile();
    if (path == null) return;

    final id = await WallpaperStorage.importFrom(path);
    if (id == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Could not import image.')));
      return;
    }
    if (!mounted) return;

    final hadWallpaper = _s.hasWallpaper;
    _apply(
      _s.copyWith(
        wallpaperId: id,
        wallpaperEnabled: true,
        backgroundOpacity: hadWallpaper ? _s.backgroundOpacity : 0.88,
        wallpaperBlur: hadWallpaper ? _s.wallpaperBlur : 12.0,
      ),
    );
  }

  Future<void> _removeWallpaper() async {
    final id = _s.wallpaperId;
    if (id != null) await WallpaperStorage.delete(id);
    if (!mounted) return;
    _apply(_s.copyWith(clearWallpaper: true));
  }

  Widget _wallpaperSection() {
    final storedFile = WallpaperStorage.resolveFile(_s.wallpaperId);
    final enabled = _s.wallpaperEnabled;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text(
            'Enable wallpaper',
            style: TextStyle(color: _kFg, fontSize: 13),
          ),
          subtitle: Text(
            storedFile == null
                ? 'Choose an image to use as background'
                : enabled
                ? 'Shown behind terminal and tabs'
                : 'Image kept — turn on to show',
            style: const TextStyle(color: _kFgMuted, fontSize: 11),
          ),
          value: enabled,
          onChanged: (v) {
            if (v && storedFile == null) {
              _pickWallpaper();
              return;
            }
            _apply(_s.copyWith(wallpaperEnabled: v));
          },
        ),
        if (storedFile != null) ...[
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Opacity(
              opacity: enabled ? 1.0 : 0.45,
              child: SizedBox(
                height: 72,
                width: double.infinity,
                child: WallpaperBackground(
                  file: storedFile,
                  opacity: _s.wallpaperOpacity,
                  blur: _s.wallpaperBlur,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            TextButton.icon(
              onPressed: _pickWallpaper,
              icon: const Icon(Icons.image_outlined, size: 16, color: _kAccent),
              label: Text(
                storedFile == null ? 'Choose image…' : 'Change image…',
                style: const TextStyle(color: _kAccent, fontSize: 13),
              ),
            ),
            if (storedFile != null) ...[
              const Spacer(),
              TextButton(
                onPressed: _removeWallpaper,
                child: const Text(
                  'Remove',
                  style: TextStyle(color: _kFgMuted, fontSize: 13),
                ),
              ),
            ],
          ],
        ),
        if (storedFile != null && enabled) ...[
          _slider(
            label: 'Opacity',
            hint: 'Image visibility',
            value: _s.wallpaperOpacity,
            min: 0.1,
            max: 1.0,
            divisions: 18,
            display: '${(_s.wallpaperOpacity * 100).round()}%',
            onChanged: (v) => _apply(_s.copyWith(wallpaperOpacity: v)),
          ),
          _slider(
            label: 'Blur',
            hint: 'Frosted-glass effect on the image',
            value: _s.wallpaperBlur,
            min: 0,
            max: 24,
            divisions: 24,
            display: _s.wallpaperBlur.toStringAsFixed(0),
            onChanged: (v) => _apply(_s.copyWith(wallpaperBlur: v)),
          ),
          _slider(
            label: 'Background fill',
            hint: 'Terminal color fill over the image',
            value: _s.backgroundOpacity,
            min: 0.5,
            max: 1.0,
            divisions: 10,
            display: '${(_s.backgroundOpacity * 100).round()}%',
            onChanged: (v) => _apply(_s.copyWith(backgroundOpacity: v)),
          ),
        ],
      ],
    );
  }

  Widget _fontDropdown() {
    final options = TerminalSettings.fontOptions;
    final value = options.contains(_s.fontFamily)
        ? _s.fontFamily
        : TerminalSettings.defaultFontFamily;
    return _settingsDropdown<String>(
      key: const Key('settings-font-dropdown'),
      value: value,
      items: [
        for (final f in options)
          DropdownMenuItem(
            value: f,
            child: Text(
              TerminalSettings.fontFamilyLabel(f),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: (v) {
        if (v != null) _apply(_s.copyWith(fontFamily: v));
      },
    );
  }

  Widget _cjkFontDropdown() {
    final options = TerminalSettings.cjkFontOptions;
    final value = options.contains(_s.cjkFontFamily)
        ? _s.cjkFontFamily
        : options.first;
    return _settingsDropdown<String>(
      value: value,
      items: [
        for (final f in options)
          DropdownMenuItem(
            value: f,
            child: Text(f, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (v) {
        if (v != null) _apply(_s.copyWith(cjkFontFamily: v));
      },
    );
  }

  Widget _controlLabel(String label, {String? hint}) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: _kFg, fontSize: 13)),
          if (hint != null) ...[
            const SizedBox(height: 2),
            Text(hint, style: const TextStyle(color: _kFgMuted, fontSize: 11)),
          ],
        ],
      ),
    );
  }

  Widget _fontWeightChips() {
    const options = [
      (FontWeight.w300, 'Light'),
      (FontWeight.w400, 'Normal'),
      (FontWeight.w500, 'Medium'),
      (FontWeight.w600, 'Semibold'),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _controlLabel(
          'Thickness of regular text',
          hint: 'Bold output is not affected',
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          children: [
            for (final (w, label) in options)
              ChoiceChip(
                label: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    color: _s.fontWeight == w ? Colors.white : _kFg,
                  ),
                ),
                selected: _s.fontWeight == w,
                selectedColor: _kAccent,
                backgroundColor: _kSurface,
                side: const BorderSide(color: _kDivider),
                onSelected: (_) => _apply(_s.copyWith(fontWeight: w)),
              ),
          ],
        ),
      ],
    );
  }

  Widget _cursorShapeChips() {
    const shapes = [
      (TerminalCursorType.block, 'Block'),
      (TerminalCursorType.underline, 'Underline'),
      (TerminalCursorType.verticalBar, 'Bar'),
    ];
    return Wrap(
      spacing: 6,
      children: [
        for (final (type, label) in shapes)
          ChoiceChip(
            label: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: _s.cursorType == type ? Colors.white : _kFg,
              ),
            ),
            selected: _s.cursorType == type,
            selectedColor: _kAccent,
            backgroundColor: _kSurface,
            side: const BorderSide(color: _kDivider),
            onSelected: (_) => _apply(_s.copyWith(cursorType: type)),
          ),
      ],
    );
  }

  Widget _slider({
    required String label,
    String? hint,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String display,
    required ValueChanged<double> onChanged,
    ValueChanged<double>? onChangeEnd,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(label, style: const TextStyle(color: _kFg, fontSize: 13)),
            const Spacer(),
            Text(
              display,
              style: const TextStyle(color: _kFgMuted, fontSize: 12),
            ),
          ],
        ),
        if (hint != null) ...[
          const SizedBox(height: 2),
          Text(hint, style: const TextStyle(color: _kFgMuted, fontSize: 11)),
        ],
        SliderTheme(
          data: SliderThemeData(
            activeTrackColor: _kAccent,
            thumbColor: _kFg,
            inactiveTrackColor: _kDivider,
          ),
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ),
      ],
    );
  }
}
