import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import '../models/transfer_task.dart';
import '../widgets/frosted_glass.dart';
import '../widgets/transfer_panel.dart';
import 'sftp_view.dart';

/// 控制 SFTP 浏览器相对终端的布局方向：停靠右侧或底部。
/// 桌面端的实际停靠位置由功能区（FeaturePanelHost）统一决定。
enum SftpPanelPosition { right, bottom }

/// 桌面端功能区里的 SFTP 页面：圆角卡片，内含文件浏览器和底部可折叠的传输区。
///
/// 只负责内容；停靠位置、尺寸和显隐由 FeaturePanelHost 管理。
class SftpPanelCard extends StatefulWidget {
  const SftpPanelCard({
    super.key,
    required this.sftp,
    required this.host,
    required this.remotePath,
    required this.transferManager,
    required this.position,
    required this.onPositionChanged,
    required this.onClose,
    this.onOpenEditorTab,
    this.background,
    this.sftpViewKey,
  });

  /// 内部 [SftpView] 的 key，供外部在显示时触发刷新。
  final GlobalKey<SftpViewState>? sftpViewKey;

  /// 卡片底色；传终端主题的 `chromeBackground` 使其与 Agent 卡片一致。
  final Color? background;
  final SftpClient sftp;
  final String host;
  final ValueNotifier<String> remotePath;
  final TransferManager transferManager;
  final SftpPanelPosition position;
  final ValueChanged<SftpPanelPosition> onPositionChanged;
  final VoidCallback onClose;

  /// 原样转发给内部的 [SftpView]。
  final void Function({
    required String path,
    required String initialContent,
    required DateTime? mtime,
  })?
  onOpenEditorTab;

  @override
  State<SftpPanelCard> createState() => _SftpPanelCardState();
}

class _SftpPanelCardState extends State<SftpPanelCard> {
  static const _kTransferListHeight = 160.0;

  bool _transfersExpanded = false;
  int _lastActive = 0;

  @override
  void initState() {
    super.initState();
    _lastActive = widget.transferManager.activeCount;
    widget.transferManager.addListener(_onTransfersChanged);
  }

  @override
  void didUpdateWidget(SftpPanelCard old) {
    super.didUpdateWidget(old);
    if (old.transferManager != widget.transferManager) {
      old.transferManager.removeListener(_onTransfersChanged);
      _lastActive = widget.transferManager.activeCount;
      widget.transferManager.addListener(_onTransfersChanged);
    }
  }

  @override
  void dispose() {
    widget.transferManager.removeListener(_onTransfersChanged);
    super.dispose();
  }

  /// 有新的活动传输时自动展开传输区。
  void _onTransfersChanged() {
    final active = widget.transferManager.activeCount;
    final started = active > _lastActive;
    _lastActive = active;
    if (started && !_transfersExpanded && mounted) {
      setState(() => _transfersExpanded = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.maybeOf(context);
    final panelColor =
        widget.background ??
        colors?.popup ??
        FrostedGlassStyle.panelFillFrosted;
    final dim = colors?.foregroundDim ?? const Color(0xFF8E8E8E);
    final manager = widget.transferManager;

    return PopupSurface(
      flat: true,
      color: panelColor,
      radius: FrostedGlassStyle.panelRadius,
      backdropBlur: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SftpView(
              key: widget.sftpViewKey,
              sftp: widget.sftp,
              host: widget.host,
              remotePath: widget.remotePath,
              transferManager: manager,
              panelPosition: widget.position,
              onPanelPositionChanged: widget.onPositionChanged,
              onClose: widget.onClose,
              onOpenEditorTab: widget.onOpenEditorTab,
            ),
          ),
          const Divider(height: 1, thickness: 1),
          ListenableBuilder(
            listenable: manager,
            builder: (context, _) {
              final tasks = manager.tasks;
              final active = manager.activeCount;
              final hasDone = tasks.any((t) => !t.isActive);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    onTap: () => setState(
                      () => _transfersExpanded = !_transfersExpanded,
                    ),
                    child: SizedBox(
                      height: 28,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Row(
                          children: [
                            Icon(
                              _transfersExpanded
                                  ? Icons.expand_more
                                  : Icons.chevron_right,
                              size: 14,
                              color: dim,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              active > 0
                                  ? 'Transfers ($active active)'
                                  : 'Transfers',
                              style: TextStyle(color: dim, fontSize: 11),
                            ),
                            const Spacer(),
                            if (_transfersExpanded && hasDone)
                              GestureDetector(
                                onTap: manager.clearDone,
                                child: Text(
                                  'Clear done',
                                  style: TextStyle(color: dim, fontSize: 10),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (_transfersExpanded)
                    SizedBox(
                      height: _kTransferListHeight,
                      child: TransferListBody(manager: manager),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
