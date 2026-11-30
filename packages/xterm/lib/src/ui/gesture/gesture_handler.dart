import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/mouse/button.dart';
import 'package:xterm/src/core/mouse/button_state.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/terminal_view.dart';
import 'package:xterm/src/ui/controller.dart';
import 'package:xterm/src/ui/gesture/gesture_detector.dart';
import 'package:xterm/src/ui/link.dart';
import 'package:xterm/src/ui/pointer_input.dart';
import 'package:xterm/src/ui/render.dart';

class TerminalGestureHandler extends StatefulWidget {
  const TerminalGestureHandler({
    super.key,
    required this.terminalView,
    required this.terminalController,
    this.child,
    this.onTapUp,
    this.onSingleTapUp,
    this.onTapDown,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.onTertiaryTapDown,
    this.onTertiaryTapUp,
    this.readOnly = false,
  });

  final TerminalViewState terminalView;

  final TerminalController terminalController;

  final Widget? child;

  final GestureTapUpCallback? onTapUp;

  final GestureTapUpCallback? onSingleTapUp;

  final GestureTapDownCallback? onTapDown;

  final GestureTapDownCallback? onSecondaryTapDown;

  final GestureTapUpCallback? onSecondaryTapUp;

  final GestureTapDownCallback? onTertiaryTapDown;

  final GestureTapUpCallback? onTertiaryTapUp;

  final bool readOnly;

  @override
  State<TerminalGestureHandler> createState() => _TerminalGestureHandlerState();
}

class _TerminalGestureHandlerState extends State<TerminalGestureHandler> {
  static const _autoScrollInterval = Duration(milliseconds: 16);
  static const _autoScrollEdgeExtent = 28.0;
  static const _autoScrollMaxLinesPerTick = 3.0;

  TerminalViewState get terminalView => widget.terminalView;

  RenderTerminal get renderTerminal => terminalView.renderTerminal;

  Offset _terminalLocal(Offset global) => renderTerminal.globalToLocal(global);

  /// Marks where the drag started. Output arriving during the drag can move that
  /// line within the buffer.
  CellAnchor? _dragStartAnchor;

  /// Null when not dragging, or once the starting line has left the buffer.
  CellOffset? get _dragStartCellOffset {
    final anchor = _dragStartAnchor;
    return anchor != null && anchor.attached ? anchor.offset : null;
  }

  LongPressStartDetails? _lastLongPressStartDetails;

  Offset? _lastDragGlobalPosition;

  Timer? _autoScrollTimer;

  /// The mouse button whose press the program received, with the pointer
  /// holding it and the cell last reported for it. Null once released.
  TerminalMouseButton? _heldButton;
  int? _heldPointer;
  CellOffset? _reportedCell;

  /// True when the program was given the latest mouse press, which leaves it the
  /// whole gesture: the terminal neither selects nor reports it again. Taps are
  /// recognized late, so this lasts until the next press.
  var _isProgramGesture = false;

  /// True when the latest mouse press asked for the terminal to handle it
  /// although the program uses the mouse.
  var _isProgramBypassed = false;

  /// The address under a press that is meant to open it. Such a press is not
  /// reported to the terminal, and neither is its release.
  String? _pressedLink;

  @override
  void dispose() {
    _stopAutoScroll(clearDragState: true);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      onPointerMove: _onPointerMove,
      onPointerHover: _onPointerHover,
      child: TerminalGestureDetector(
        child: widget.child,
        onTapUp: widget.onTapUp,
        onSingleTapUp: onSingleTapUp,
        onTapDown: onTapDown,
        onSecondaryTapDown: onSecondaryTapDown,
        onSecondaryTapUp: onSecondaryTapUp,
        onTertiaryTapDown: onSecondaryTapDown,
        onTertiaryTapUp: onSecondaryTapUp,
        onLongPressStart: onLongPressStart,
        onLongPressMoveUpdate: onLongPressMoveUpdate,
        onDragStart: onDragStart,
        onDragUpdate: onDragUpdate,
        onDragEnd: (_) => _stopAutoScroll(clearDragState: true),
        onDragCancel: () => _stopAutoScroll(clearDragState: true),
        onDoubleTapDown: onDoubleTapDown,
      ),
    );
  }

  // ── mouse reporting ───────────────────────────────────────────────────────

  // A mouse is reported from its raw events. Gesture recognizers report a press
  // late and drop the release of a press that turns into a drag.

  void _onPointerDown(PointerDownEvent event) {
    final button = _deviceButtonToTerminal(event.buttons);
    final isMouse = event.kind == PointerDeviceKind.mouse;
    // Decided here, before the tap clears the selection.
    _pressedLink =
        button == TerminalMouseButton.left ? _linkToOpen(event.position) : null;
    _isProgramGesture = false;
    _isProgramBypassed = isMouse && _isBypassModifierPressed;
    if (!isMouse || button == null || _pressedLink != null) return;
    // Without drags the program cannot select, so the terminal still does.
    if (!_shouldSendTapEvent ||
        !widget.terminalController.shouldSendPointerInput(PointerInput.drag)) {
      return;
    }
    if (!_report(button, TerminalMouseButtonState.down, event.position)) return;

    _isProgramGesture = true;
    _heldButton = button;
    _heldPointer = event.pointer;
    _reportedCell = _cellAt(event.position);
    if (button == TerminalMouseButton.left &&
        widget.terminalController.selection != null) {
      widget.terminalController.clearSelection();
    }
  }

  String? _linkToOpen(Offset globalPosition) {
    if (terminalView.widget.onOpenLink == null) return null;
    final wanted = terminalLinksOpenOnTap
        ? widget.terminalController.selection == null
        : isTerminalLinkModifierPressed;
    return wanted ? terminalView.linkAt(globalPosition)?.url : null;
  }

  void _onPointerUp(PointerUpEvent event) => _release(event);

  void _onPointerCancel(PointerCancelEvent event) => _release(event);

  void _release(PointerEvent event) {
    final button = _heldButton;
    if (button == null || event.pointer != _heldPointer) return;
    _heldButton = null;
    _heldPointer = null;
    _report(button, TerminalMouseButtonState.up, event.position);
  }

  /// Fired while a button is held and the pointer moves (?1002h / ?1003h).
  void _onPointerMove(PointerMoveEvent event) {
    final button = _heldButton;
    if (button == null || event.pointer != _heldPointer) return;
    final cell = _cellAt(event.position);
    if (cell == _reportedCell) return;
    _reportedCell = cell;
    _report(
      button,
      TerminalMouseButtonState.down,
      event.position,
      motion: true,
    );
  }

  CellOffset _cellAt(Offset globalPosition) =>
      renderTerminal.getCellOffset(_terminalLocal(globalPosition));

  /// Returns false if the program does not want this event.
  bool _report(
    TerminalMouseButton button,
    TerminalMouseButtonState state,
    Offset globalPosition, {
    bool motion = false,
  }) {
    return renderTerminal.mouseEvent(
      button,
      state,
      _terminalLocal(globalPosition),
      shift: HardwareKeyboard.instance.isShiftPressed,
      alt: HardwareKeyboard.instance.isAltPressed,
      ctrl: HardwareKeyboard.instance.isControlPressed,
      motion: motion,
    );
  }

  /// Shift, or Option on macOS, keeps the mouse for selecting text and opening
  /// the context menu, as in other terminals.
  static bool get _isBypassModifierPressed =>
      HardwareKeyboard.instance.isShiftPressed ||
      (defaultTargetPlatform == TargetPlatform.macOS &&
          HardwareKeyboard.instance.isAltPressed);

  /// Fired when the pointer moves without any button held (?1003h only).
  void _onPointerHover(PointerHoverEvent event) {
    if (widget.terminalView.widget.terminal.mouseMode !=
        MouseMode.upDownScrollMove) {
      return;
    }
    if (!widget.terminalController.shouldSendPointerInput(PointerInput.move)) {
      return;
    }
    renderTerminal.mouseEvent(
      TerminalMouseButton.none,
      TerminalMouseButtonState.down,
      renderTerminal.globalToLocal(event.position),
      motion: true,
    );
  }

  static TerminalMouseButton? _deviceButtonToTerminal(int buttons) {
    if (buttons & kPrimaryButton != 0) return TerminalMouseButton.left;
    if (buttons & kMiddleMouseButton != 0) return TerminalMouseButton.middle;
    if (buttons & kSecondaryButton != 0) return TerminalMouseButton.right;
    return null;
  }

  // ── tap / click helpers ───────────────────────────────────────────────────

  bool get _shouldSendTapEvent =>
      !widget.readOnly &&
      !_isProgramBypassed &&
      widget.terminalController.shouldSendPointerInput(PointerInput.tap);

  void _tapDown(
    GestureTapDownCallback? callback,
    TapDownDetails details,
    TerminalMouseButton button, {
    bool forceCallback = false,
  }) {
    var handled = _isProgramGesture;
    if (!handled && _shouldSendTapEvent) {
      handled = renderTerminal.mouseEvent(
        button,
        TerminalMouseButtonState.down,
        details.localPosition,
        shift: HardwareKeyboard.instance.isShiftPressed,
        alt: HardwareKeyboard.instance.isAltPressed,
        ctrl: HardwareKeyboard.instance.isControlPressed,
      );
    }
    if (!handled || forceCallback) {
      callback?.call(details);
    }
  }

  void _tapUp(
    GestureTapUpCallback? callback,
    TapUpDetails details,
    TerminalMouseButton button, {
    bool forceCallback = false,
  }) {
    var handled = _isProgramGesture;
    if (!handled && _shouldSendTapEvent) {
      handled = renderTerminal.mouseEvent(
        button,
        TerminalMouseButtonState.up,
        details.localPosition,
        shift: HardwareKeyboard.instance.isShiftPressed,
        alt: HardwareKeyboard.instance.isAltPressed,
        ctrl: HardwareKeyboard.instance.isControlPressed,
      );
    }
    if (!handled || forceCallback) {
      callback?.call(details);
    }
  }

  void onTapDown(TapDownDetails details) {
    if (_pressedLink != null) return;
    _tapDown(
      widget.onTapDown,
      details,
      TerminalMouseButton.left,
      forceCallback: true,
    );
  }

  void onSingleTapUp(TapUpDetails details) {
    final link = _pressedLink;
    if (link != null) {
      if (terminalView.linkAt(details.globalPosition)?.url == link) {
        terminalView.widget.onOpenLink?.call(link);
      }
      return;
    }
    _tapUp(widget.onSingleTapUp, details, TerminalMouseButton.left);
  }

  void onSecondaryTapDown(TapDownDetails details) {
    _tapDown(widget.onSecondaryTapDown, details, TerminalMouseButton.right);
  }

  void onSecondaryTapUp(TapUpDetails details) {
    _tapUp(widget.onSecondaryTapUp, details, TerminalMouseButton.right);
  }

  void onTertiaryTapDown(TapDownDetails details) {
    _tapDown(widget.onTertiaryTapDown, details, TerminalMouseButton.middle);
  }

  void onTertiaryTapUp(TapUpDetails details) {
    _tapUp(widget.onTertiaryTapUp, details, TerminalMouseButton.right);
  }

  void onDoubleTapDown(TapDownDetails details) {
    if (_pressedLink != null || _isProgramGesture) return;
    renderTerminal.selectWord(_terminalLocal(details.globalPosition));
  }

  void onLongPressStart(LongPressStartDetails details) {
    _lastLongPressStartDetails = details;
    renderTerminal.selectWord(_terminalLocal(details.globalPosition));
  }

  void onLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    renderTerminal.selectWord(
      _terminalLocal(_lastLongPressStartDetails!.globalPosition),
      _terminalLocal(details.globalPosition),
    );
  }

  // ── drag / selection ──────────────────────────────────────────────────────

  void onDragStart(DragStartDetails details) {
    if (_isProgramGesture) return;
    _lastDragGlobalPosition = details.globalPosition;
    final local = _terminalLocal(details.globalPosition);
    final start = renderTerminal.getCellOffset(local);
    _dragStartAnchor?.dispose();
    _dragStartAnchor =
        terminalView.widget.terminal.buffer.createAnchorFromOffset(start);

    details.kind == PointerDeviceKind.mouse
        ? renderTerminal.selectCharactersFromCellOffset(start)
        : renderTerminal.selectWord(local);
    _updateAutoScroll(local);
  }

  void onDragUpdate(DragUpdateDetails details) {
    if (_isProgramGesture) return;
    _lastDragGlobalPosition = details.globalPosition;
    _updateDragSelection();
    _updateAutoScroll(_terminalLocal(_lastDragGlobalPosition!));
  }

  void _updateAutoScroll(Offset localPosition) {
    if (_autoScrollDelta(localPosition) == 0) {
      _stopAutoScroll();
      return;
    }

    _autoScrollTimer ??= Timer.periodic(
      _autoScrollInterval,
      (_) => _autoScrollSelection(),
    );
  }

  double _autoScrollDelta(Offset localPosition) {
    final height = renderTerminal.size.height;
    if (height <= 0) {
      return 0;
    }

    final lineHeight = renderTerminal.lineHeight;
    if (lineHeight <= 0) {
      return 0;
    }

    final overscroll = localPosition.dy < _autoScrollEdgeExtent
        ? localPosition.dy - _autoScrollEdgeExtent
        : localPosition.dy > height - _autoScrollEdgeExtent
            ? localPosition.dy - height + _autoScrollEdgeExtent
            : 0.0;

    if (overscroll == 0) {
      return 0;
    }

    final lines = (overscroll.abs() / _autoScrollEdgeExtent).clamp(
      0.25,
      _autoScrollMaxLinesPerTick,
    );
    return overscroll.sign * lineHeight * lines;
  }

  void _autoScrollSelection() {
    final dragStartCell = _dragStartCellOffset;
    final dragPosition = _lastDragGlobalPosition;
    if (dragStartCell == null || dragPosition == null) {
      _stopAutoScroll(clearDragState: true);
      return;
    }

    final delta = _autoScrollDelta(_terminalLocal(dragPosition));
    if (delta == 0 || !terminalView.scrollBy(delta)) {
      _stopAutoScroll();
      return;
    }

    _updateDragSelection();
  }

  void _updateDragSelection() {
    final dragStartCell = _dragStartCellOffset;
    final dragPosition = _lastDragGlobalPosition;
    if (dragStartCell == null || dragPosition == null) {
      return;
    }

    renderTerminal.selectCharactersFromCellOffset(
      dragStartCell,
      renderTerminal.getCellOffset(_terminalLocal(dragPosition)),
    );
  }

  void _stopAutoScroll({bool clearDragState = false}) {
    _autoScrollTimer?.cancel();
    _autoScrollTimer = null;
    if (clearDragState) {
      _lastDragGlobalPosition = null;
      _dragStartAnchor?.dispose();
      _dragStartAnchor = null;
    }
  }
}
