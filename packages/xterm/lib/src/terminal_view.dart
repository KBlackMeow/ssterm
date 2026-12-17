import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/link_detector.dart';
import 'package:xterm/src/core/mouse/mode.dart';

import 'package:xterm/src/core/input/keys.dart';
import 'package:xterm/src/terminal.dart';
import 'package:xterm/src/ui/controller.dart';
import 'package:xterm/src/ui/cursor_type.dart';
import 'package:xterm/src/ui/custom_text_edit.dart';
import 'package:xterm/src/ui/gesture/gesture_handler.dart';
import 'package:xterm/src/ui/input_map.dart';
import 'package:xterm/src/ui/keyboard_listener.dart';
import 'package:xterm/src/ui/keyboard_visibility.dart';
import 'package:xterm/src/ui/link.dart';
import 'package:xterm/src/ui/render.dart';
import 'package:xterm/src/ui/scroll_handler.dart';
import 'package:xterm/src/ui/shortcut/actions.dart';
import 'package:xterm/src/ui/shortcut/shortcuts.dart';
import 'package:xterm/src/ui/terminal_text_style.dart';
import 'package:xterm/src/ui/terminal_theme.dart';
import 'package:xterm/src/ui/themes.dart';

class TerminalView extends StatefulWidget {
  const TerminalView(
    this.terminal, {
    super.key,
    this.controller,
    this.theme = TerminalThemes.defaultTheme,
    this.textStyle = const TerminalStyle(),
    this.textScaler,
    this.padding,
    this.scrollController,
    this.autoResize = true,
    this.backgroundOpacity = 1,
    this.focusNode,
    this.autofocus = false,
    this.onTapUp,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.mouseCursor = SystemMouseCursors.text,
    this.keyboardType = TextInputType.text,
    this.keyboardAppearance = Brightness.dark,
    this.cursorType = TerminalCursorType.block,
    this.alwaysShowCursor = false,
    this.cursorBlink = true,
    this.cursorBlinkPeriodMs = 530,
    this.deleteDetection = false,
    this.shortcuts,
    this.onKeyEvent,
    this.readOnly = false,
    this.hardwareKeyboardOnly = false,
    this.simulateScroll = true,
    this.linkMode = TerminalLinkMode.disabled,
    this.onOpenLink,
    this.onLinkHover,
  });

  /// The underlying terminal that this widget renders.
  final Terminal terminal;

  final TerminalController? controller;

  /// The theme to use for this terminal.
  final TerminalTheme theme;

  /// The style to use for painting characters.
  final TerminalStyle textStyle;

  final TextScaler? textScaler;

  /// Padding around the inner [Scrollable] widget.
  final EdgeInsets? padding;

  /// Scroll controller for the inner [Scrollable] widget.
  final ScrollController? scrollController;

  /// Should this widget automatically notify the underlying terminal when its
  /// size changes. [true] by default.
  final bool autoResize;

  /// Opacity of the terminal background. Set to 0 to make the terminal
  /// background transparent.
  final double backgroundOpacity;

  /// An optional focus node to use as the focus node for this widget.
  final FocusNode? focusNode;

  /// True if this widget will be selected as the initial focus when no other
  /// node in its scope is currently focused.
  final bool autofocus;

  /// Callback for when the user taps on the terminal.
  final void Function(TapUpDetails, CellOffset)? onTapUp;

  /// Function called when the user taps on the terminal with a secondary
  /// button.
  final void Function(TapDownDetails, CellOffset)? onSecondaryTapDown;

  /// Function called when the user stops holding down a secondary button.
  final void Function(TapUpDetails, CellOffset)? onSecondaryTapUp;

  /// The mouse cursor for mouse pointers that are hovering over the terminal.
  /// [SystemMouseCursors.text] by default.
  final MouseCursor mouseCursor;

  /// The type of information for which to optimize the text input control.
  /// [TextInputType.text] by default.
  final TextInputType keyboardType;

  /// The appearance of the keyboard. [Brightness.dark] by default.
  ///
  /// This setting is only honored on iOS devices.
  final Brightness keyboardAppearance;

  /// The type of cursor to use. [TerminalCursorType.block] by default.
  final TerminalCursorType cursorType;

  /// Whether to always show the cursor. This is useful for debugging.
  /// [false] by default.
  final bool alwaysShowCursor;

  /// Whether the cursor blinks when the terminal has focus. [true] by default.
  final bool cursorBlink;

  /// Cursor blink period in milliseconds. [530] by default.
  final int cursorBlinkPeriodMs;

  /// Workaround to detect delete key for platforms and IMEs that does not
  /// emit hardware delete event. Prefered on mobile platforms. [false] by
  /// default.
  final bool deleteDetection;

  /// Shortcuts for this terminal. This has higher priority than input handler
  /// of the terminal If not provided, [defaultTerminalShortcuts] will be used.
  final Map<ShortcutActivator, Intent>? shortcuts;

  /// Keyboard event handler of the terminal. This has higher priority than
  /// [shortcuts] and input handler of the terminal.
  final FocusOnKeyEventCallback? onKeyEvent;

  /// True if no input should send to the terminal.
  final bool readOnly;

  /// True if only hardware keyboard events should be used as input. This will
  /// also prevent any on-screen keyboard to be shown.
  final bool hardwareKeyboardOnly;

  /// If true, when the terminal is in alternate buffer (for example running
  /// vim, man, etc), if the application does not declare that it can handle
  /// scrolling, the terminal will simulate scrolling by sending up/down arrow
  /// keys to the application. This is standard behavior for most terminal
  /// emulators. True by default.
  final bool simulateScroll;

  /// Whether web addresses in the text are detected, and how they are shown.
  final TerminalLinkMode linkMode;

  /// Called when a link is activated: by a click while Command (macOS) or
  /// Control is held, or by a tap on touch platforms while nothing is
  /// selected. Such a click is not reported to the terminal.
  final ValueChanged<String>? onOpenLink;

  /// Called when the link under the mouse changes, with null once there is
  /// none, and when the link modifier key is pressed or released over one.
  final ValueChanged<TerminalLinkHover?>? onLinkHover;

  @override
  State<TerminalView> createState() => TerminalViewState();
}

class TerminalViewState extends State<TerminalView> {
  static bool get _hideImeOnScroll =>
      defaultTargetPlatform == TargetPlatform.macOS;

  Timer? _showInputAfterScrollTimer;
  late FocusNode _focusNode;

  late final ShortcutManager _shortcutManager;

  final _customTextEditKey = GlobalKey<CustomTextEditState>();

  final _scrollableKey = GlobalKey<ScrollableState>();

  final _viewportKey = GlobalKey();

  String? _composingText;

  bool _wasInAltBuffer = false;

  bool _isAltBuffer = false;

  /// Cached mouse mode. NeverScrollableScrollPhysics is applied only when
  /// mouseMode == upDownScrollMove (\e[?1003h — vim with "set mouse=a").
  /// All other modes (including upDownScroll used by claude CLI) get
  /// ClampingScrollPhysics so the Scrollable can show main-buffer history.
  MouseMode _mouseMode = MouseMode.none;

  /// DECSCUSR-overridden cursor type. Null means use widget.cursorType.
  TerminalCursorType? _decscusrCursorType;

  /// OSC 11-overridden background color (0xRRGGBB). Null means use theme.
  int? _backgroundOverride;

  late TerminalController _controller;

  late ScrollController _scrollController;

  /// Where the mouse is while it is over the terminal.
  Offset? _mousePosition;

  /// The link last passed to [TerminalView.onLinkHover], and where it was.
  TerminalLink? _hoveredLink;

  bool _linkModifierPressed = false;

  bool _linkHoverRefreshScheduled = false;

  RenderTerminal get renderTerminal =>
      _viewportKey.currentContext!.findRenderObject() as RenderTerminal;

  @override
  void initState() {
    _focusNode = widget.focusNode ?? FocusNode();
    _controller = widget.controller ?? TerminalController();
    _scrollController = widget.scrollController ?? ScrollController();
    if (_hideImeOnScroll) {
      _scrollController.addListener(_onScrollForInput);
    }
    _shortcutManager = ShortcutManager(
      shortcuts: widget.shortcuts ?? defaultTerminalShortcuts,
    );
    _wasInAltBuffer = widget.terminal.isUsingAltBuffer;
    _isAltBuffer = _wasInAltBuffer;
    _mouseMode = widget.terminal.mouseMode;
    _decscusrCursorType =
        _cursorTypeFromDecscusr(widget.terminal.decscusrShape);
    _backgroundOverride = widget.terminal.backgroundOverride;
    widget.terminal.addListener(_onTerminalStateChange);
    _focusNode.addListener(_onFocusChanged);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    super.initState();
  }

  @override
  void didUpdateWidget(TerminalView oldWidget) {
    if (oldWidget.focusNode != widget.focusNode) {
      _focusNode.removeListener(_onFocusChanged);
      if (oldWidget.focusNode == null) {
        _focusNode.dispose();
      }
      _focusNode = widget.focusNode ?? FocusNode();
      _focusNode.addListener(_onFocusChanged);
    }
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller == null) {
        _controller.dispose();
      }
      _controller = widget.controller ?? TerminalController();
    }
    if (oldWidget.scrollController != widget.scrollController) {
      if (_hideImeOnScroll) {
        _scrollController.removeListener(_onScrollForInput);
      }
      if (oldWidget.scrollController == null) {
        _scrollController.dispose();
      }
      _scrollController = widget.scrollController ?? ScrollController();
      if (_hideImeOnScroll) {
        _scrollController.addListener(_onScrollForInput);
      }
    }
    if (oldWidget.terminal != widget.terminal) {
      oldWidget.terminal.removeListener(_onTerminalStateChange);
      _wasInAltBuffer = widget.terminal.isUsingAltBuffer;
      _isAltBuffer = _wasInAltBuffer;
      _mouseMode = widget.terminal.mouseMode;
      _decscusrCursorType =
          _cursorTypeFromDecscusr(widget.terminal.decscusrShape);
      _backgroundOverride = widget.terminal.backgroundOverride;
      widget.terminal.addListener(_onTerminalStateChange);
    }
    _shortcutManager.shortcuts = widget.shortcuts ?? defaultTerminalShortcuts;
    _scheduleLinkHoverRefresh();
    super.didUpdateWidget(oldWidget);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _showInputAfterScrollTimer?.cancel();
    if (_hideImeOnScroll) {
      _scrollController.removeListener(_onScrollForInput);
    }
    _focusNode.removeListener(_onFocusChanged);
    widget.terminal.removeListener(_onTerminalStateChange);
    if (widget.focusNode == null) {
      _focusNode.dispose();
    }
    if (widget.controller == null) {
      _controller.dispose();
    }
    if (widget.scrollController == null) {
      _scrollController.dispose();
    }
    _shortcutManager.dispose();
    super.dispose();
  }

  void _onScrollForInput() {
    if (widget.hardwareKeyboardOnly ||
        widget.readOnly ||
        _composingText != null) {
      return;
    }
    final edit = _customTextEditKey.currentState;
    if (edit == null || !edit.hasInputConnection) return;
    edit.hideForScroll();
    _showInputAfterScrollTimer?.cancel();
    _showInputAfterScrollTimer = Timer(const Duration(milliseconds: 150), () {
      if (mounted) _customTextEditKey.currentState?.showAfterScroll();
    });
  }

  @override
  Widget build(BuildContext context) {
    Widget child = Scrollable(
      key: _scrollableKey,
      controller: _scrollController,
      // Lock the Scrollable when TerminalScrollGestureHandler is active in
      // the alternate buffer. It forwards scroll to the PTY either as mouse
      // wheel reports or simulated arrow keys. In the main buffer, scrolling
      // still shows session history.
      physics:
          (_isAltBuffer && (_mouseMode.reportScroll || widget.simulateScroll))
              ? const NeverScrollableScrollPhysics()
              : const ClampingScrollPhysics(),
      viewportBuilder: (context, offset) {
        return _TerminalView(
          key: _viewportKey,
          terminal: widget.terminal,
          controller: _controller,
          offset: offset,
          // Padding is applied by the outer [Container]; the render object
          // shares the same coordinate system as [paintLine] (origin at 0).
          padding: EdgeInsets.zero,
          autoResize: widget.autoResize,
          textStyle: widget.textStyle,
          textScaler: widget.textScaler ?? MediaQuery.textScalerOf(context),
          theme: widget.theme,
          focusNode: _focusNode,
          cursorType: _decscusrCursorType ?? widget.cursorType,
          alwaysShowCursor: widget.alwaysShowCursor,
          cursorBlink: widget.cursorBlink,
          cursorBlinkPeriodMs: widget.cursorBlinkPeriodMs,
          onEditableRect: _onEditableRect,
          composingText: _composingText,
          linkMode: widget.linkMode,
        );
      },
    );

    child = NotificationListener<ScrollUpdateNotification>(
      onNotification: (_) {
        _scheduleLinkHoverRefresh();
        return false;
      },
      child: child,
    );

    child = TerminalScrollGestureHandler(
      terminal: widget.terminal,
      simulateScroll: widget.simulateScroll,
      getCellOffset: (offset) => renderTerminal.getCellOffset(offset),
      getLineHeight: () => renderTerminal.lineHeight,
      onInteraction: _onScrollInteraction,
      child: child,
    );

    if (!widget.hardwareKeyboardOnly) {
      child = CustomTextEdit(
        key: _customTextEditKey,
        focusNode: _focusNode,
        autofocus: widget.autofocus,
        inputType: widget.keyboardType,
        keyboardAppearance: widget.keyboardAppearance,
        deleteDetection: widget.deleteDetection,
        onInsert: _onInsert,
        onDelete: () {
          _clearSelectionOnInput();
          _scrollToBottom();
          widget.terminal.keyInput(TerminalKey.backspace);
        },
        onComposing: _onComposing,
        onAction: (action) {
          _clearSelectionOnInput();
          _scrollToBottom();
          // Android sends TextInputAction.newline when the user presses the
          // virtual keyboard's enter key.
          if (action == TextInputAction.done ||
              action == TextInputAction.newline) {
            widget.terminal.keyInput(TerminalKey.enter);
          }
        },
        onKeyEvent: _handleKeyEvent,
        readOnly: widget.readOnly,
        child: child,
      );
    } else if (!widget.readOnly) {
      // Only listen for key input from a hardware keyboard.
      child = CustomKeyboardListener(
        child: child,
        focusNode: _focusNode,
        autofocus: widget.autofocus,
        onInsert: _onInsert,
        onComposing: _onComposing,
        onKeyEvent: _handleKeyEvent,
      );
    }

    child = TerminalActions(
      terminal: widget.terminal,
      controller: _controller,
      child: child,
    );

    child = KeyboardVisibilty(
      onKeyboardShow: _onKeyboardShow,
      child: child,
    );

    child = TerminalGestureHandler(
      terminalView: this,
      terminalController: _controller,
      onTapUp: _onTapUp,
      onTapDown: _onTapDown,
      onSecondaryTapDown:
          widget.onSecondaryTapDown != null ? _onSecondaryTapDown : null,
      onSecondaryTapUp:
          widget.onSecondaryTapUp != null ? _onSecondaryTapUp : null,
      readOnly: widget.readOnly,
      child: child,
    );

    child = MouseRegion(
      cursor: _hoveredLink != null && _linkModifierPressed
          ? SystemMouseCursors.click
          : widget.mouseCursor,
      onHover: (event) {
        _mousePosition = event.position;
        _updateLinkHover();
      },
      onExit: (_) {
        _mousePosition = null;
        _updateLinkHover();
      },
      child: child,
    );

    final baseBackground = _backgroundOverride == null
        ? widget.theme.background
        : Color(_backgroundOverride! | 0xFF000000);
    child = Container(
      color: baseBackground.withValues(alpha: widget.backgroundOpacity),
      padding: widget.padding,
      child: child,
    );

    return child;
  }

  /// The link at [globalPosition], or null if there is none.
  TerminalLink? linkAt(Offset globalPosition) {
    final renderObject = _viewportKey.currentContext?.findRenderObject();
    if (renderObject is! RenderTerminal) return null;
    return renderObject.linkAt(renderObject.globalToLocal(globalPosition));
  }

  bool _onHardwareKey(KeyEvent event) {
    if (_mousePosition != null) _updateLinkHover();
    // Only observes: the key is still delivered as usual.
    return false;
  }

  /// Output and scrolling move text under a mouse that is not moving.
  void _scheduleLinkHoverRefresh() {
    if (_mousePosition == null || _linkHoverRefreshScheduled) return;
    _linkHoverRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _linkHoverRefreshScheduled = false;
      if (mounted) _updateLinkHover();
    });
  }

  void _updateLinkHover() {
    final renderObject = _viewportKey.currentContext?.findRenderObject();
    if (renderObject is! RenderTerminal) return;
    final position = _mousePosition;
    renderObject.hoverPosition =
        position == null ? null : renderObject.globalToLocal(position);

    final link = position == null ? null : linkAt(position);
    final pressed = link != null && isTerminalLinkModifierPressed;
    final previous = _hoveredLink;
    if (link?.url == previous?.url &&
        link?.begin == previous?.begin &&
        link?.end == previous?.end &&
        pressed == _linkModifierPressed) {
      return;
    }

    final cursorChanged =
        (previous != null && _linkModifierPressed) != (link != null && pressed);
    _hoveredLink = link;
    _linkModifierPressed = pressed;
    if (cursorChanged) setState(() {});
    widget.onLinkHover?.call(
      link == null
          ? null
          : TerminalLinkHover(
              url: link.url,
              globalPosition: position!,
              modifierPressed: pressed,
            ),
    );
  }

  void requestKeyboard() {
    _customTextEditKey.currentState?.requestKeyboard();
  }

  /// Call when this view becomes visible again (e.g. tab switch) to refresh
  /// layout so the cursor aligns with the buffer.
  void syncAfterShown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        renderTerminal.syncViewportSize(forceResize: true);
        renderTerminal.markNeedsLayout();
      } catch (_) {}
      if (widget.hardwareKeyboardOnly) {
        _focusNode.requestFocus();
      } else {
        requestKeyboard();
      }
    });
  }

  void closeKeyboard() {
    _customTextEditKey.currentState?.closeKeyboard();
  }

  /// Releases platform text input and focus before this view is removed.
  ///
  /// Desktop IMEs, especially macOS IMK, can keep native state tied to the
  /// focused text client. Closing it before tab teardown avoids racing the
  /// platform text input channel with render/controller disposal.
  void releaseInput() {
    _customTextEditKey.currentState?.beginTeardown();
    closeKeyboard();
    _focusNode.unfocus();
  }

  Rect get cursorRect {
    return renderTerminal.cursorOffset & renderTerminal.cellSize;
  }

  Rect get globalCursorRect {
    return renderTerminal.localToGlobal(renderTerminal.cursorOffset) &
        renderTerminal.cellSize;
  }

  /// Scroll the main-buffer viewport by [delta] pixels during drag selection.
  /// Returns true when the scroll position changed.
  bool scrollBy(double delta) {
    if (widget.terminal.isUsingAltBuffer) {
      return false;
    }

    final position = _scrollableKey.currentState?.position;
    if (position == null || !_scrollController.hasClients) {
      return false;
    }

    final target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );

    if (target == position.pixels) {
      return false;
    }

    position.jumpTo(target);
    return true;
  }

  void _onTapUp(TapUpDetails details) {
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onTapUp?.call(details, offset);
  }

  void _onTapDown(_) {
    if (_controller.selection != null) {
      _controller.clearSelection();
    } else {
      if (!widget.hardwareKeyboardOnly) {
        _customTextEditKey.currentState?.requestKeyboard();
      } else {
        _focusNode.requestFocus();
      }
    }
  }

  void _onSecondaryTapDown(TapDownDetails details) {
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onSecondaryTapDown?.call(details, offset);
  }

  void _onSecondaryTapUp(TapUpDetails details) {
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onSecondaryTapUp?.call(details, offset);
  }

  bool get hasInputConnection {
    return _customTextEditKey.currentState?.hasInputConnection == true;
  }

  /// Full-screen apps (e.g. Claude) redraw in place, so the selection anchors
  /// never scroll away. Drop the selection as soon as the user sends input.
  void _clearSelectionOnInput() {
    if (_controller.selection != null) {
      _controller.clearSelection();
    }
  }

  void _onInsert(String text) {
    _clearSelectionOnInput();
    final key = charToTerminalKey(text.trim());

    // On mobile platforms there is no guarantee that virtual keyboard will
    // generate hardware key events. So we need first try to send the key
    // as a hardware key event. If it fails, then we send it as a text input.
    final consumed = key == null ? false : widget.terminal.keyInput(key);

    if (!consumed) {
      widget.terminal.textInput(text);
    }

    _scrollToBottom();
  }

  void _onComposing(String? text) {
    setState(() => _composingText = text);
  }

  KeyEventResult _handleKeyEvent(FocusNode focusNode, KeyEvent event) {
    final resultOverride = widget.onKeyEvent?.call(focusNode, event);
    if (resultOverride != null && resultOverride != KeyEventResult.ignored) {
      return resultOverride;
    }

    // ignore: invalid_use_of_protected_member
    final shortcutResult = _shortcutManager.handleKeypress(
      focusNode.context!,
      event,
    );

    if (shortcutResult != KeyEventResult.ignored) {
      return shortcutResult;
    }

    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }

    final key = keyToTerminalKey(event.logicalKey);

    if (key == null) {
      return KeyEventResult.ignored;
    }

    final handled = widget.terminal.keyInput(
      key,
      ctrl: HardwareKeyboard.instance.isControlPressed,
      alt: HardwareKeyboard.instance.isAltPressed,
      shift: HardwareKeyboard.instance.isShiftPressed,
    );

    if (handled) {
      _clearSelectionOnInput();
      _scrollToBottom();
    }

    return handled ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  void _onKeyboardShow() {
    if (_focusNode.hasFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToBottom();
      });
    }
  }

  void _onScrollInteraction() {
    // Do not close the TextInput connection — that breaks CJK IME on macOS.
    if (_composingText != null && mounted) {
      setState(() => _composingText = null);
    }
  }

  /// Convert a raw DECSCUSR Ps value to [TerminalCursorType].
  /// Returns null when ps == 0 (let widget.cursorType take effect).
  static TerminalCursorType? _cursorTypeFromDecscusr(int ps) {
    switch (ps) {
      case 1:
      case 2:
        return TerminalCursorType.block;
      case 3:
      case 4:
        return TerminalCursorType.underline;
      case 5:
      case 6:
        return TerminalCursorType.verticalBar;
      default:
        return null;
    }
  }

  void _onTerminalStateChange() {
    _scheduleLinkHoverRefresh();
    final isAlt = widget.terminal.isUsingAltBuffer;
    final mouseMode = widget.terminal.mouseMode;
    final newShape = widget.terminal.decscusrShape;
    final newBackground = widget.terminal.backgroundOverride;
    final altChanged = isAlt != _wasInAltBuffer;
    final mouseModeChanged = mouseMode != _mouseMode;
    final shapeChanged =
        _cursorTypeFromDecscusr(newShape) != _decscusrCursorType;
    final backgroundChanged = newBackground != _backgroundOverride;

    if (altChanged || mouseModeChanged || shapeChanged || backgroundChanged) {
      if (altChanged && !isAlt) {
        // Exiting alt buffer: scroll to the bottom of main buffer history.
        _scrollToBottom();
        if (!widget.hardwareKeyboardOnly && _focusNode.hasFocus) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) requestKeyboard();
          });
        }
      }
      // Entering alt buffer: do NOT jumpTo(0). render.dart's _stickToBottom=true
      // snaps the Scrollable to the correct bottom position in performLayout,
      // where the alt buffer content is rendered at effectiveScrollPixels=0.

      if (mounted) {
        setState(() {
          _isAltBuffer = isAlt;
          _mouseMode = mouseMode;
          _decscusrCursorType = _cursorTypeFromDecscusr(newShape);
          _backgroundOverride = newBackground;
        });
      }
    }
    _wasInAltBuffer = isAlt;
  }

  void _onFocusChanged() {
    if (!widget.terminal.reportFocusMode) return;
    widget.terminal.onOutput?.call(_focusNode.hasFocus ? '\x1b[I' : '\x1b[O');
  }

  void _onEditableRect(Rect rect, Rect caretRect) {
    _customTextEditKey.currentState?.setEditableRect(rect, caretRect);
  }

  void _scrollToBottom() {
    final position = _scrollableKey.currentState?.position;
    if (position != null) {
      position.jumpTo(position.maxScrollExtent);
    }
  }
}

class _TerminalView extends LeafRenderObjectWidget {
  const _TerminalView({
    super.key,
    required this.terminal,
    required this.controller,
    required this.offset,
    required this.padding,
    required this.autoResize,
    required this.textStyle,
    required this.textScaler,
    required this.theme,
    required this.focusNode,
    required this.cursorType,
    required this.alwaysShowCursor,
    required this.cursorBlink,
    required this.cursorBlinkPeriodMs,
    this.onEditableRect,
    this.composingText,
    required this.linkMode,
  });

  final Terminal terminal;

  final TerminalController controller;

  final ViewportOffset offset;

  final EdgeInsets padding;

  final bool autoResize;

  final TerminalStyle textStyle;

  final TextScaler textScaler;

  final TerminalTheme theme;

  final FocusNode focusNode;

  final TerminalCursorType cursorType;

  final bool alwaysShowCursor;

  final bool cursorBlink;

  final int cursorBlinkPeriodMs;

  final EditableRectCallback? onEditableRect;

  final String? composingText;

  final TerminalLinkMode linkMode;

  @override
  RenderTerminal createRenderObject(BuildContext context) {
    return RenderTerminal(
      terminal: terminal,
      controller: controller,
      offset: offset,
      padding: padding,
      autoResize: autoResize,
      textStyle: textStyle,
      textScaler: textScaler,
      theme: theme,
      focusNode: focusNode,
      cursorType: cursorType,
      alwaysShowCursor: alwaysShowCursor,
      cursorBlink: cursorBlink,
      cursorBlinkPeriodMs: cursorBlinkPeriodMs,
      onEditableRect: onEditableRect,
      composingText: composingText,
      linkMode: linkMode,
    );
  }

  @override
  void updateRenderObject(BuildContext context, RenderTerminal renderObject) {
    renderObject
      ..terminal = terminal
      ..controller = controller
      ..offset = offset
      ..padding = padding
      ..autoResize = autoResize
      ..textStyle = textStyle
      ..textScaler = textScaler
      ..theme = theme
      ..focusNode = focusNode
      ..cursorType = cursorType
      ..alwaysShowCursor = alwaysShowCursor
      ..cursorBlink = cursorBlink
      ..cursorBlinkPeriodMs = cursorBlinkPeriodMs
      ..onEditableRect = onEditableRect
      ..composingText = composingText
      ..linkMode = linkMode;
  }
}
