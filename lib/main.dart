import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:window_manager/window_manager.dart';

import 'dialogs/connect_dialog.dart';
import 'dialogs/password_prompt_dialog.dart';
import 'io/output_pipe.dart';
import 'services/credential_storage.dart';
import 'models/app_config.dart';
import 'models/command.dart';
import 'models/commands_store.dart';
import 'models/agent_config.dart';
import 'models/feature_panel.dart';
import 'models/tab_model.dart';
import 'models/terminal_settings.dart';
import 'models/saved_hosts_store.dart';
import 'models/ssh_config.dart';
import 'models/ssh_host.dart';
import 'services/host_key_verifier.dart';
import 'services/bundled_skills.dart';
import 'services/file_write_service.dart';
import 'services/local_pty_service.dart';
import 'services/local_shell_discovery.dart';
import 'services/login_shell_environment.dart';
import 'services/local_shell_wrapper.dart';
import 'services/port_forward_service.dart';
import 'services/remote_home.dart';
import 'services/rust_terminal_core.dart';
import 'services/rust_terminal_bridge.dart';
import 'services/session_logger.dart';
import 'services/llm_service.dart';
import 'services/mcp_service.dart';
import 'services/skill_service.dart';
import 'services/startup_appearance.dart';
import 'services/ssh_connection.dart';
import 'services/background_command_executor.dart';
import 'services/command_execution_history.dart';
import 'services/wallpaper_storage.dart';
import 'utils/app_dir.dart';
import 'utils/fd_limit.dart';
import 'utils/ssh_error_messages.dart';
import 'views/file_editor_view.dart';
import 'views/settings/settings_sheet.dart' show SettingsPage;
import 'widgets/cmd_picker_button.dart';
import 'widgets/ai_assistant_panel.dart';
import 'widgets/feature_panel_host.dart';
import 'widgets/ai_assistant_button.dart';
import 'widgets/frosted_glass.dart';
import 'widgets/split_view.dart';
import 'widgets/terminal_surface.dart'
    show TerminalSurface, TerminalContextMenuConfig;
import 'models/transfer_task.dart';
import 'views/sftp_view.dart' show SftpView, SftpViewState;
import 'views/ssh_session_view.dart';
import 'widgets/transfer_panel.dart';
import 'widgets/wallpaper_background.dart';

part 'app/main_local.dart';
part 'app/main_ssh.dart';
part 'app/main_chrome.dart';
part 'app/main_desktop_home.dart';
part 'app/main_mobile.dart';
part 'app/main_mobile_nav.dart';
part 'app/main_mobile_connections.dart';
part 'app/main_views.dart';

final _initialLocalShells = LocalShellDiscovery.discoverSync();
final _localShellLoginEnvironmentResolver = LoginShellEnvironmentResolver();

/// Initialize Flutter and the desktop window, then start background services.
/// The file descriptor limit must be raised before launching any shell.
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Must run before the first Pty.start: spawned shells inherit RLIMIT_NOFILE
  // from this process, and macOS's default 256 is too low for plugin-heavy
  // zsh setups.
  raiseFileDescriptorLimit();

  // Linux's first PTY reuses this login PATH probe. On macOS the visible
  // shell starts through system login in login mode, matching Terminal.app.
  if (Platform.isLinux) {
    final shell = LocalShellDiscovery.defaultShell(_initialLocalShells);
    unawaited(_localShellLoginEnvironmentResolver.resolvePath(shell));
  }

  // Register bundled DYNAMIC skills (Dart functions that produce SKILL.md
  // content with live runtime data — see services/bundled_skills.dart)
  // BEFORE SkillService.init() so they're merged into the catalogue on
  // the very first sweep.  Order matters: registration is sync + cheap,
  // init() is async + reads the asset manifest.
  registerDefaultBundledSkills();

  // Flutter renders controls immediately over the native wallpaper. Loading
  // Flutter's copy of that image must never delay the terminal's first frame.
  if (Platform.isMacOS) {
    final config = AppConfig.loadStartupSnapshot(
      File('${appBasePath()}/.ssterm/config.json'),
    );
    final wallpaperReady = _prepareMacWallpaper(config);
    runApp(
      SsTermApp(
        initialConfig: config,
        startupWallpaperReady: config.terminal.hasWallpaper
            ? wallpaperReady
            : null,
      ),
    );
    unawaited(_finishMacStartup(wallpaperReady));
  }

  // Custom title bar: hide the OS-drawn caption strip and let the tab bar take
  // its place (Chrome / Edge / Windows Terminal style). On macOS the native
  // traffic-light buttons stay visible; on Windows/Linux we draw our own
  // min/max/close controls inside the tab bar.
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    await windowManager.ensureInitialized();
    if (Platform.isMacOS) {
      // The native runner already established the visible window. Keep plugin
      // registration early (the tab bar queries it), but apply the remaining
      // window settings and start auxiliary services after controls are painted.
      await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
    }
    // Pin a default size and `center: true` here on purpose:
    //   • macOS's `applicationSupportsSecureRestorableState = true` (see
    //     AppDelegate.swift) makes the OS restore the previous frame on
    //     launch, which clobbers the `center()` call we make in
    //     MainFlutterWindow.swift's awakeFromNib.  Without `size:` +
    //     `center: true` here, `window_manager`'s ready-to-show hook
    //     also leaves the OS-restored frame untouched and the window
    //     ends up wherever it was last closed (commonly the lower-left
    //     after some accidental resize during dev).
    //   • Setting both anchors EVERY launch to a known-good frame.  We
    //     can layer in per-user window-state persistence later via
    //     `windowManager.getBounds()` + SharedPreferences if needed;
    //     the predictable default beats inheriting a random frame.
    //   • Same 960×720 default as `MainFlutterWindow.defaultContentSize`
    //     so the Swift and Dart hints don't fight each other.
    const windowOptions = WindowOptions(
      size: Size(960, 720),
      minimumSize: Size(640, 480),
      center: true,
      titleBarStyle: TitleBarStyle.hidden,
      windowButtonVisibility: true,
      backgroundColor: Color(0xFF1E1E1E),
    );
    if (Platform.isMacOS) {
      await windowManager.setBrightness(Brightness.dark);
    }
    if (Platform.isMacOS) {
      await windowManager.waitUntilReadyToShow(windowOptions);
    } else if (Platform.isWindows) {
      // The Windows runner already supplies the initial size and position.
      // Keep the plugin's native taskbar setup, then configure only the
      // properties the runner cannot establish before showing.
      await windowManager.waitUntilReadyToShow();
      await windowManager.setTitleBarStyle(
        TitleBarStyle.hidden,
        windowButtonVisibility: true,
      );
      await windowManager.setMinimumSize(const Size(640, 480));
      await windowManager.setBackgroundColor(const Color(0xFF1E1E1E));
      await windowManager.show();
      await windowManager.focus();
    } else {
      await windowManager.waitUntilReadyToShow(windowOptions, () async {
        await windowManager.show();
        await windowManager.focus();
      });
    }
  }

  if (!Platform.isMacOS) {
    runApp(const SsTermApp());
  }

  // Terminal startup does not use Skills. Agent requests await startupReady,
  // so even a request made before the scan completes gets the full catalogue.
  unawaited(
    SkillService.startInitialLoad().then((_) {
      LlmService.refreshSystemPrompt();
    }),
  );
}

Future<void> _prepareMacWallpaper(AppConfig config) async {
  try {
    final settings = config.terminal;
    if (settings.hasWallpaper) {
      final file = WallpaperStorage.resolveFile(settings.wallpaperId);
      if (file != null) await preloadStartupWallpaper(file);
    }
  } catch (_) {
    // An unavailable wallpaper must not keep the native backdrop in place.
  }
}

Future<void> _finishMacStartup(Future<void> wallpaperReady) async {
  final binding = WidgetsBinding.instance;
  await wallpaperReady;
  await waitForStartupWallpaperFrame(binding);
  await const MethodChannel(
    'ssterm/startup_appearance',
  ).invokeMethod<void>('ready');
}

/// 构建全局 `MaterialApp`，统一设置应用标题、深色 Material 3 主题和首页。
/// 平台窗口初始化在 `main()` 中完成，不放在 widget 生命周期里。
class SsTermApp extends StatelessWidget {
  const SsTermApp({super.key, this.initialConfig, this.startupWallpaperReady});

  final AppConfig? initialConfig;
  final Future<void>? startupWallpaperReady;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SSTerm',
      debugShowCheckedModeBanner: false,
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        fontFamily: Platform.isWindows ? 'Segoe UI' : null,
        fontFamilyFallback: Platform.isWindows
            ? const ['Microsoft YaHei']
            : null,
      ),
      themeMode: ThemeMode.dark,
      home: TerminalHome(
        initialConfig: initialConfig,
        startupWallpaperReady: startupWallpaperReady,
      ),
    );
  }
}

// Chrome palette — foreground; backgrounds come from [TerminalSettings].
const _kFgActive = Color(0xFFD4D4D4);
const _kFgInactive = Color(0xFF8E8E8E);
const _kTabRadius = 6.0;

// ── Tab model ────────────────────────────────────────────────────────────────
typedef _Tab = AppTab;
typedef _TabKind = AppTabKind;

// ── Home ──────────────────────────────────────────────────────────────────────
/// 桌面和移动端共享的主应用状态入口。负责初始化配置、创建首个标签、加载 SSH
/// 主机，并在销毁时关闭 Agent 服务及标签持有的会话资源。
class TerminalHome extends StatefulWidget {
  const TerminalHome({
    super.key,
    this.initialConfig,
    this.startupWallpaperReady,
  });

  final AppConfig? initialConfig;
  final Future<void>? startupWallpaperReady;

  @override
  State<TerminalHome> createState() => _TerminalHomeState();
}

// ─────────────────────────────────────────────────────────────────────────────
// Lifecycle only — state init, disposal, and top-level build dispatch.
// All business logic lives in _TerminalHomeLocalMethods / _TerminalHomeSshMethods.
// All UI building lives in _TerminalHomeViewMethods.
// ─────────────────────────────────────────────────────────────────────────────
class _TerminalHomeState extends _TerminalHomeViewMethods {
  final _commandHistory = CommandExecutionHistory(
    onError: (error) {
      stderr.writeln('[agent history] $error');
    },
  );

  @override
  CommandExecutionHistory get commandHistory => _commandHistory;

  @override
  void initState() {
    super.initState();
    final wallpaperReady = widget.startupWallpaperReady;
    if (wallpaperReady != null) {
      _startupWallpaperPending = true;
      unawaited(
        wallpaperReady.then((_) {
          if (mounted) setState(() => _startupWallpaperPending = false);
        }),
      );
    }
    final initialConfig = widget.initialConfig;
    if (initialConfig != null) {
      _config = initialConfig;
      if (initialConfig.cachedShells.isNotEmpty) {
        _localShells = initialConfig.cachedShells;
      }
    }
    // iOS sandbox forbids forkpty(); local shell is unavailable on iOS/iPadOS.
    // Start with an SSH connect dialog instead of a doomed local tab.
    if (!Platform.isIOS) {
      _newLocalTab(LocalShellDiscovery.defaultShell(_localShells));
    }
    if (Platform.isMacOS) {
      unawaited(
        WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) {
          if (mounted) _loadHomeServices(initialConfig);
        }),
      );
    } else {
      _loadHomeServices(initialConfig);
    }
  }

  void _loadHomeServices(AppConfig? initialConfig) {
    _loadSshHosts();
    if (initialConfig != null) {
      _onConfigReady(initialConfig);
    } else {
      AppConfig.load().then((c) {
        if (!mounted) return;
        setState(() {
          _config = c;
          // Prefer the persisted list (includes WSL distros on Windows) over the
          // boot-time sync discovery. Falls back to the sync result when the
          // config has nothing yet (first launch).
          if (c.cachedShells.isNotEmpty) _localShells = c.cachedShells;
        });
        _onConfigReady(c);
      });
    }
  }

  void _onConfigReady(AppConfig c) {
    // Background diff: only setState + save when the discovered list
    // actually differs from what we just restored. This keeps subsequent
    // `+` clicks free of any discovery cost and avoids gratuitous rebuilds
    // of the chrome (which would otherwise thrash the paragraph caches of
    // every open terminal).
    unawaited(_refreshLocalShellsIfChanged());
    // Connect to enabled MCP servers in the background — slow/offline
    // servers must never block the app from becoming interactive.
    McpService.onToolsChanged = () {
      LlmService.refreshSystemPrompt();
    };
    try {
      McpService.init(c.agent?.mcpServers ?? []);
    } catch (_) {
      // MCP init failure is non-fatal; the user can retry from Settings.
    }
  }

  @override
  void dispose() {
    McpService.shutdown();
    for (final t in _tabs) {
      t.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: Theme.of(context).copyWith(
        extensions: {
          AppColors.fromBackground(_config.terminal.chromeBackground),
        },
      ),
      child: Shortcuts(
        shortcuts: {
          LogicalKeySet(LogicalKeyboardKey.meta, LogicalKeyboardKey.comma):
              const _OpenSettingsIntent(),
          LogicalKeySet(LogicalKeyboardKey.meta, LogicalKeyboardKey.keyW):
              const _CloseTabIntent(),
        },
        child: Actions(
          actions: {
            _OpenSettingsIntent: CallbackAction<_OpenSettingsIntent>(
              onInvoke: (_) {
                _openSettings();
                return null;
              },
            ),
            _CloseTabIntent: CallbackAction<_CloseTabIntent>(
              onInvoke: (_) {
                _requestCloseTab(_active);
                return null;
              },
            ),
          },
          child: (Platform.isIOS || Platform.isAndroid)
              ? _buildMobileChrome()
              : _buildChrome(),
        ),
      ), // Theme
    );
  }
}
