/// 应用设置文件的读取与写入入口。界面位置、缓存的 Shell 列表和 Agent
/// 配置由此聚合；缺失或无法读取配置时使用默认值，以保证首次启动可用。
library;

import 'dart:convert';
import 'dart:io';

import '../utils/app_dir.dart';

import '../services/local_shell_discovery.dart';
import '../widgets/ai_assistant_panel.dart' show AiPanelPosition;
import 'agent_config.dart';
import 'feature_panel.dart';
import 'terminal_settings.dart';

/// 聚合跨页面的用户设置，包括终端外观、SFTP/Agent 面板位置与尺寸、已发现 Shell
/// 缓存和 Agent 配置。静态加载/保存方法负责文件持久化。
class AppConfig {
  AppConfig({
    TerminalSettings? terminal,
    AiPanelPosition? agentPosition,
    this.agentSize,
    FeaturePanelPosition? featurePanelPosition,
    this.featurePanelWidth,
    this.featurePanelHeight,
    List<LocalShellOption>? cachedShells,
    this.agent,
  }) : terminal = terminal ?? TerminalSettings(),
       featurePanelPosition =
           featurePanelPosition ?? FeaturePanelPosition.right,
       agentPosition = agentPosition ?? AiPanelPosition.bottom,
       cachedShells = cachedShells ?? const <LocalShellOption>[];

  /// 终端字体、主题、光标和壁纸等显示设置。
  TerminalSettings terminal;

  /// Agent 面板的停靠边；没有配置时默认停靠底部。
  AiPanelPosition agentPosition;

  /// Agent 面板沿停靠方向的尺寸；`null` 表示使用默认尺寸。
  double? agentSize;

  /// 桌面端功能区（Agent / SFTP 共用）的停靠边；全局设置，默认右侧。
  FeaturePanelPosition featurePanelPosition;

  /// 功能区停靠右侧时的宽度；`null` 表示使用默认值。
  double? featurePanelWidth;

  /// 功能区停靠底部时的高度；`null` 表示使用默认值。
  double? featurePanelHeight;

  /// 最近发现的本地 Shell 列表缓存，用于快速构建新终端菜单。
  List<LocalShellOption> cachedShells;

  /// Agent、provider、工具和安全策略配置；首次启动时可为空。
  AgentConfig? agent;

  static Future<File> _file() async {
    final dir = await appDataDir();
    return File('${dir.path}/config.json');
  }

  /// 读取应用配置；文件不存在或内容损坏时返回默认配置，保证启动继续进行。
  static Future<AppConfig> load() async {
    final f = await _file();
    if (!await f.exists()) return AppConfig();
    try {
      final json = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return AppConfig.fromJson(json);
    } catch (_) {
      return AppConfig();
    }
  }

  /// Read the small, local macOS startup snapshot without yielding before
  /// runApp. The native runner has already read this file for its backdrop.
  /// Async filesystem completions can otherwise delay creation of all Flutter
  /// controls. Normal loads and writes retain their asynchronous path.
  static AppConfig loadStartupSnapshot(File file) {
    try {
      return AppConfig.fromJson(
        jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
      );
    } catch (_) {
      return AppConfig();
    }
  }

  /// 将持久化字段转换为设置模型，并兼容旧版 Agent 面板字段名。
  factory AppConfig.fromJson(Map<String, dynamic> json) {
    final agentPosition =
        json['agentPosition'] ?? json['agent2Position'] ?? json['aiPosition'];
    final agentSize = json['agentSize'] ?? json['agent2Size'] ?? json['aiSize'];
    return AppConfig(
      terminal: TerminalSettings.fromJson(
        json['terminal'] as Map<String, dynamic>?,
      ),
      agentPosition: agentPosition == 'right'
          ? AiPanelPosition.right
          : AiPanelPosition.bottom,
      agentSize: (agentSize as num?)?.toDouble(),
      featurePanelPosition: json['featurePanelPosition'] == 'bottom'
          ? FeaturePanelPosition.bottom
          : FeaturePanelPosition.right,
      featurePanelWidth: (json['featurePanelWidth'] as num?)?.toDouble(),
      featurePanelHeight: (json['featurePanelHeight'] as num?)?.toDouble(),
      cachedShells: _decodeShells(json['cachedShells']),
      agent: AgentConfig.fromJson(json['agent'] as Map<String, dynamic>?),
    );
  }

  /// 将当前设置序列化并写入应用配置文件。
  Future<void> save() async {
    final f = await _file();
    await f.writeAsString(const JsonEncoder.withIndent('  ').convert(toJson()));
  }

  Map<String, dynamic> toJson() => {
    'terminal': terminal.toJson(),
    'agentPosition': agentPosition == AiPanelPosition.bottom
        ? 'bottom'
        : 'right',
    if (agentSize != null) 'agentSize': agentSize,
    'featurePanelPosition': featurePanelPosition == FeaturePanelPosition.bottom
        ? 'bottom'
        : 'right',
    if (featurePanelWidth != null) 'featurePanelWidth': featurePanelWidth,
    if (featurePanelHeight != null) 'featurePanelHeight': featurePanelHeight,
    if (cachedShells.isNotEmpty)
      'cachedShells': cachedShells.map((s) => s.toJson()).toList(),
    if (agent != null) 'agent': agent!.toJson(),
  };

  static List<LocalShellOption> _decodeShells(Object? raw) {
    if (raw is! List) return const [];
    final out = <LocalShellOption>[];
    for (final item in raw) {
      if (item is Map<String, dynamic>) {
        final shell = LocalShellOption.fromJson(item);
        if (shell != null) out.add(shell);
      }
    }
    return out;
  }
}
