import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/feature_panel.dart';
import 'frosted_glass.dart';

/// 桌面端标签内容区的两段式布局：shell 区域 + 功能区。
///
/// 功能区一次只显示 [active] 指定的一个功能（Agent 或 SFTP）。两个功能的
/// widget 始终保留在树中（IndexedStack + Offstage），隐藏或切换时不销毁，
/// 因此滚动位置、输入草稿、SFTP 目录等状态都会保留。
///
/// 功能区停靠在 [position] 指定的一侧，尺寸由 [width]/[height] 给出（分别对应
/// 右侧停靠的宽度与底部停靠的高度，`null` 使用默认值）。显示时会按窗口尺寸夹紧，
/// 但不会改写已保存的值。
///
/// 拖拽分隔条期间 shell 区域保持拖拽开始时的尺寸（只裁剪不重排），松手后才
/// 应用新尺寸，因此终端和远端 PTY 只会 resize 一次。
class FeaturePanelHost extends StatefulWidget {
  const FeaturePanelHost({
    super.key,
    required this.child,
    required this.active,
    required this.position,
    required this.onSizeChanged,
    this.agent,
    this.sftp,
    this.width,
    this.height,
    this.background,
  });

  /// shell 区域（终端或分屏）。
  final Widget child;

  /// Agent 功能的内容；为 `null` 表示该标签没有此功能。
  final Widget? agent;

  /// SFTP 功能的内容；为 `null` 表示该标签没有此功能。
  final Widget? sftp;

  /// 当前显示的功能；`null` 表示功能区收起。
  final FeaturePanel? active;

  final FeaturePanelPosition position;

  /// 右侧停靠时的宽度偏好值。
  final double? width;

  /// 底部停靠时的高度偏好值。
  final double? height;

  /// 拖拽结束后回调，参数是当前停靠方向下的新尺寸偏好值。
  final ValueChanged<double> onSizeChanged;

  /// 功能区底色（卡片外 8px 边距区域），默认使用弹窗底色。内容自带卡片外观。
  final Color? background;

  static const double minPanel = 240;
  static const double minShellWidth = 320;
  static const double minShellHeight = 120;
  static const double defaultWidth = 380;
  static const double defaultHeight = 280;
  static const double _handleThickness = 6;
  static const double _margin = 8;

  @override
  State<FeaturePanelHost> createState() => _FeaturePanelHostState();
}

class _FeaturePanelHostState extends State<FeaturePanelHost> {
  /// 拖拽过程中的临时尺寸；`null` 表示不在拖拽。
  double? _dragExtent;

  /// 拖拽开始时 shell 区域的尺寸，拖拽期间保持不变。
  Size? _frozenShell;

  final GlobalKey _shellKey = GlobalKey();

  bool get _right => widget.position == FeaturePanelPosition.right;
  bool get _open => widget.active != null;

  double _clamp(double extent, double total) {
    final shellMin = _right
        ? FeaturePanelHost.minShellWidth
        : FeaturePanelHost.minShellHeight;
    final max = math.max(
      FeaturePanelHost.minPanel,
      total - shellMin - FeaturePanelHost._handleThickness,
    );
    return extent.clamp(FeaturePanelHost.minPanel, max).toDouble();
  }

  double _preferred() =>
      (_right ? widget.width : widget.height) ??
      (_right ? FeaturePanelHost.defaultWidth : FeaturePanelHost.defaultHeight);

  void _onDragStart() {
    final box = _shellKey.currentContext?.findRenderObject() as RenderBox?;
    _frozenShell = box?.size;
  }

  void _onDragUpdate(double delta, double total) {
    setState(() {
      final current = _dragExtent ?? _clamp(_preferred(), total);
      _dragExtent = _clamp(current - delta, total);
    });
  }

  void _onDragEnd() {
    final value = _dragExtent;
    setState(() {
      _dragExtent = null;
      _frozenShell = null;
    });
    if (value != null) widget.onSizeChanged(value);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final total = _right ? constraints.maxWidth : constraints.maxHeight;
        // 让 shell 与功能区的交界落在整物理像素上：交界在小数像素时，两侧半透明底色
        // 各盖住该像素的一部分，会漏出背后的壁纸，形成一条细亮线。
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final rawExtent = _clamp(_dragExtent ?? _preferred(), total);
        final shellExtent = ((total - rawExtent) * dpr).roundToDouble() / dpr;
        final extent = total - shellExtent;
        final frozen = _frozenShell;

        // 结构始终保持不变（只改参数），避免 shell 与功能区被重新挂载。
        final shell = Expanded(
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.topLeft,
              minWidth: frozen?.width,
              maxWidth: frozen?.width,
              minHeight: frozen?.height,
              maxHeight: frozen?.height,
              child: KeyedSubtree(key: _shellKey, child: widget.child),
            ),
          ),
        );

        final panelColor =
            widget.background ??
            AppColors.maybeOf(context)?.popup ??
            FrostedGlassStyle.panelFillFrosted;

        // 拖拽热区叠在功能区靠 shell 一侧的边缘上，不占布局宽度，也没有可见的色条，
        // 两个区域直接相接、边界处无缝。
        final handle = Positioned(
          left: 0,
          top: 0,
          right: _right ? null : 0,
          bottom: _right ? 0 : null,
          width: _right ? FeaturePanelHost._handleThickness : null,
          height: _right ? null : FeaturePanelHost._handleThickness,
          child: MouseRegion(
            cursor: _right
                ? SystemMouseCursors.resizeColumn
                : SystemMouseCursors.resizeRow,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => _onDragStart(),
              onPanUpdate: (d) =>
                  _onDragUpdate(_right ? d.delta.dx : d.delta.dy, total),
              onPanEnd: (_) => _onDragEnd(),
              onPanCancel: _onDragEnd,
            ),
          ),
        );

        final index = switch (widget.active) {
          FeaturePanel.agent => 0,
          FeaturePanel.sftp => 1,
          null => 0,
        };
        const m = FeaturePanelHost._margin;
        final panel = Offstage(
          offstage: !_open,
          child: ColoredBox(
            color: panelColor,
            child: SizedBox(
              width: _right ? extent : null,
              height: _right ? null : extent,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Padding(
                      padding: _right
                          ? const EdgeInsets.fromLTRB(0, m, m, m)
                          : const EdgeInsets.fromLTRB(m, 0, m, m),
                      child: IndexedStack(
                        index: index,
                        children: [
                          widget.agent ?? const SizedBox.shrink(),
                          widget.sftp ?? const SizedBox.shrink(),
                        ],
                      ),
                    ),
                  ),
                  handle,
                ],
              ),
            ),
          ),
        );

        return Flex(
          direction: _right ? Axis.horizontal : Axis.vertical,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [shell, panel],
        );
      },
    );
  }
}
