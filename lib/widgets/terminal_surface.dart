import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../models/terminal_settings.dart';
import '../services/wallpaper_storage.dart';
import 'frosted_glass.dart';
import 'terminal_links.dart';
import 'wallpaper_background.dart';

const _kFgActive = Color(0xFFD4D4D4);
const _kFgInactive = Color(0xFF8E8E8E);

/// 鼠标在链接上停留多久后显示提示；按住打开链接的修饰键时立即显示。
const _kLinkTooltipDelay = Duration(milliseconds: 500);

/// 终端右键/长按菜单的能力配置，集中提供复制、粘贴、选择及自定义操作回调；
/// 菜单组件据此决定显示哪些项目。
class TerminalContextMenuConfig {
  const TerminalContextMenuConfig({
    required this.controller,
    this.canSplit = false,
    this.isSplit = false,
    this.onSplitHorizontal,
    this.onSplitVertical,
  });

  final TerminalController controller;
  final bool canSplit;
  final bool isSplit;
  final VoidCallback? onSplitHorizontal;
  final VoidCallback? onSplitVertical;
}

/// Terminal view with optional full-bleed wallpaper behind semi-transparent cells.
class TerminalSurface extends StatefulWidget {
  const TerminalSurface({
    super.key,
    required this.terminal,
    required this.settings,
    this.viewKey,
    this.padding = const EdgeInsets.all(6),
    this.autofocus = true,
    // IME (e.g. Chinese) needs [CustomTextEdit] / TextInput, not hardware keys only.
    this.hardwareKeyboardOnly = false,
    this.contextMenu,

    /// When false, wallpaper is expected from a parent (e.g. app chrome / tab bar).
    this.includeWallpaper = true,
    this.linkLauncher = launchInBrowser,
  });

  final Terminal terminal;
  final TerminalSettings settings;
  final GlobalKey<TerminalViewState>? viewKey;
  final EdgeInsets padding;
  final bool autofocus;
  final bool hardwareKeyboardOnly;
  final TerminalContextMenuConfig? contextMenu;
  final bool includeWallpaper;

  /// 打开终端链接的方式；默认调起系统浏览器。
  final TerminalUrlLauncher linkLauncher;

  @override
  State<TerminalSurface> createState() => _TerminalSurfaceState();
}

class _TerminalSurfaceState extends State<TerminalSurface> {
  final _ownViewKey = GlobalKey<TerminalViewState>();

  final _linkTooltip = ValueNotifier<({String url, Offset anchor})?>(null);

  Timer? _linkTooltipTimer;

  /// 鼠标当前所在的链接；点击后提示收起，但仍记着它，避免松开修饰键时又弹出。
  String? _hoveredUrl;

  GlobalKey<TerminalViewState> get _viewKey => widget.viewKey ?? _ownViewKey;

  @override
  void dispose() {
    _linkTooltipTimer?.cancel();
    _linkTooltip.dispose();
    super.dispose();
  }

  void _onLinkHover(TerminalLinkHover? hover) {
    if (hover == null) {
      _hoveredUrl = null;
      _hideLinkTooltip();
      return;
    }
    final isNewLink = hover.url != _hoveredUrl;
    _hoveredUrl = hover.url;
    if (isNewLink) _hideLinkTooltip();
    if (_linkTooltip.value != null) return;

    void show() {
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      _linkTooltip.value = (
        url: hover.url,
        anchor: box.globalToLocal(hover.globalPosition),
      );
    }

    if (hover.modifierPressed) {
      _linkTooltipTimer?.cancel();
      show();
    } else if (isNewLink) {
      _linkTooltipTimer = Timer(_kLinkTooltipDelay, show);
    }
  }

  void _hideLinkTooltip() {
    _linkTooltipTimer?.cancel();
    _linkTooltipTimer = null;
    _linkTooltip.value = null;
  }

  void _openLink(String url) {
    _hideLinkTooltip();
    if (terminalLinksOpenOnTap) {
      showTerminalLinkSheet(context, url, launcher: widget.linkLauncher);
    } else {
      confirmAndOpenTerminalLink(context, url, launcher: widget.linkLauncher);
    }
  }

  void _showContextMenu(BuildContext context, Offset position) {
    final config = widget.contextMenu!;
    final terminal = widget.terminal;
    final link = widget.settings.detectLinks
        ? _viewKey.currentState?.linkAt(position)?.url
        : null;
    _hideLinkTooltip();
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final relativeRect = RelativeRect.fromRect(
      position & Size.zero,
      Offset.zero & overlay.size,
    );

    showFrostedMenu<String>(
      context: context,
      position: relativeRect,
      items: [
        if (link != null) ...[
          PopupMenuItem<String>(
            value: 'open_link',
            height: 36,
            child: _menuRow(Icons.open_in_browser, 'Open Link'),
          ),
          PopupMenuItem<String>(
            value: 'copy_link',
            height: 36,
            child: _menuRow(Icons.link, 'Copy Link'),
          ),
          const PopupMenuDivider(height: 1),
        ],
        PopupMenuItem<String>(
          value: 'copy',
          height: 36,
          child: _menuRow(Icons.content_copy, 'Copy'),
        ),
        PopupMenuItem<String>(
          value: 'paste',
          height: 36,
          child: _menuRow(Icons.content_paste, 'Paste'),
        ),
        if (config.canSplit) ...[
          const PopupMenuDivider(height: 1),
          PopupMenuItem<String>(
            value: 'split_h',
            height: 36,
            child: _menuRow(Icons.vertical_split, 'Split horizontally'),
          ),
          PopupMenuItem<String>(
            value: 'split_v',
            height: 36,
            child: _menuRow(Icons.splitscreen, 'Split vertically'),
          ),
        ],
      ],
    ).then((value) async {
      if (value == 'open_link') {
        if (mounted) _openLink(link!);
      } else if (value == 'copy_link') {
        await Clipboard.setData(ClipboardData(text: link!));
      } else if (value == 'copy') {
        final selection = config.controller.selection;
        if (selection != null) {
          final text = terminal.buffer.getText(selection);
          if (text.isNotEmpty) {
            await Clipboard.setData(ClipboardData(text: text));
          }
        }
      } else if (value == 'paste') {
        final data = await Clipboard.getData('text/plain');
        if (data?.text != null && data!.text!.isNotEmpty) {
          terminal.paste(data.text!);
          config.controller.clearSelection();
        }
      } else if (value == 'split_h') {
        config.onSplitHorizontal?.call();
      } else if (value == 'split_v') {
        config.onSplitVertical?.call();
      }
    });
  }

  static Widget _menuRow(IconData icon, String label) {
    return Row(
      children: [
        Icon(icon, size: 13, color: _kFgInactive),
        const SizedBox(width: 8),
        Text(label, style: const TextStyle(color: _kFgActive, fontSize: 13)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.settings;
    final terminal = widget.terminal;
    final contextMenu = widget.contextMenu;
    final theme = t.resolveTheme();
    // The terminal core owns OSC 11 formatting; the Flutter surface supplies
    // the actual active theme color. This updates existing tabs when users
    // change themes without coupling xterm to Flutter's Color type.
    terminal.capabilities = terminal.capabilities.copyWith(
      backgroundRgb: theme.background.toARGB32() & 0xffffff,
    );
    final terminalView = TerminalView(
      key: _viewKey,
      terminal,
      controller: contextMenu?.controller,
      theme: theme,
      textStyle: t.toTerminalStyle(),
      cursorType: t.cursorType,
      cursorBlink: t.cursorBlink,
      cursorBlinkPeriodMs: t.cursorBlinkPeriodMs,
      textScaler: TextScaler.linear(t.textScale),
      padding: widget.padding,
      autofocus: widget.autofocus,
      hardwareKeyboardOnly: widget.hardwareKeyboardOnly,
      keyboardType: TextInputType.text,
      backgroundOpacity: t.effectiveBackgroundOpacity,
      onSecondaryTapUp: contextMenu != null
          ? (details, _) => _showContextMenu(context, details.globalPosition)
          : null,
      linkMode: t.resolveLinkMode(touch: terminalLinksOpenOnTap),
      onOpenLink: t.detectLinks ? _openLink : null,
      onLinkHover: _onLinkHover,
    );

    final wallpaper = widget.includeWallpaper && t.hasWallpaper
        ? WallpaperStorage.resolveFile(t.wallpaperId)
        : null;

    return Stack(
      fit: wallpaper == null ? StackFit.passthrough : StackFit.expand,
      children: [
        if (wallpaper != null)
          WallpaperBackground(
            key: const ValueKey('terminal-wallpaper'),
            file: wallpaper,
            opacity: t.wallpaperOpacity,
            blur: t.wallpaperBlur,
          ),
        Listener(
          key: const ValueKey('terminal-view'),
          onPointerDown: (_) => _hideLinkTooltip(),
          child: terminalView,
        ),
        ValueListenableBuilder(
          valueListenable: _linkTooltip,
          builder: (context, tip, _) => tip == null
              ? const SizedBox.shrink()
              : TerminalLinkTooltip(url: tip.url, anchor: tip.anchor),
        ),
      ],
    );
  }
}
