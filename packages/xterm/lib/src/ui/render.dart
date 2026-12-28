import 'dart:async';
import 'dart:math' show max;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:xterm/src/core/buffer/buffer.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/buffer/range.dart';
import 'package:xterm/src/core/buffer/segment.dart';
import 'package:xterm/src/core/link_detector.dart';
import 'package:xterm/src/core/mouse/button.dart';
import 'package:xterm/src/core/mouse/button_state.dart';
import 'package:xterm/src/terminal.dart';
import 'package:xterm/src/ui/controller.dart';
import 'package:xterm/src/ui/cursor_type.dart';
import 'package:xterm/src/ui/link.dart';
import 'package:xterm/src/ui/painter.dart';
import 'package:xterm/src/ui/selection_mode.dart';
import 'package:xterm/src/ui/terminal_size.dart';
import 'package:xterm/src/ui/terminal_text_style.dart';
import 'package:xterm/src/ui/terminal_theme.dart';

typedef EditableRectCallback = void Function(Rect rect, Rect caretRect);

class RenderTerminal extends RenderBox with RelayoutWhenSystemFontsChangeMixin {
  RenderTerminal({
    required Terminal terminal,
    required TerminalController controller,
    required ViewportOffset offset,
    required EdgeInsets padding,
    required bool autoResize,
    required TerminalStyle textStyle,
    required TextScaler textScaler,
    required TerminalTheme theme,
    required FocusNode focusNode,
    required TerminalCursorType cursorType,
    required bool alwaysShowCursor,
    required bool cursorBlink,
    required int cursorBlinkPeriodMs,
    EditableRectCallback? onEditableRect,
    String? composingText,
    TerminalLinkMode linkMode = TerminalLinkMode.disabled,
  })  : _terminal = terminal,
        _linkMode = linkMode,
        _controller = controller,
        _offset = offset,
        _padding = padding,
        _autoResize = autoResize,
        _focusNode = focusNode,
        _cursorType = cursorType,
        _alwaysShowCursor = alwaysShowCursor,
        _cursorBlink = cursorBlink,
        _cursorBlinkPeriodMs = cursorBlinkPeriodMs,
        _onEditableRect = onEditableRect,
        _composingText = composingText,
        _painter = TerminalPainter(
          theme: theme,
          textStyle: textStyle,
          textScaler: textScaler,
          terminal: terminal,
        );

  Terminal _terminal;
  set terminal(Terminal terminal) {
    if (_terminal == terminal) return;
    if (attached) _terminal.removeListener(_onTerminalChange);
    _terminal = terminal;
    _painter.terminal = terminal;
    _colorOverridesVersion = terminal.colorOverridesVersion;
    _painter.clearColorCache();
    _clearLineLayers();
    if (attached) _terminal.addListener(_onTerminalChange);
    _resizeTerminalIfNeeded();
    markNeedsLayout();
  }

  TerminalController _controller;
  set controller(TerminalController controller) {
    if (_controller == controller) return;
    if (attached) _controller.removeListener(_onControllerUpdate);
    _controller = controller;
    if (attached) _controller.addListener(_onControllerUpdate);
    markNeedsLayout();
  }

  ViewportOffset _offset;
  set offset(ViewportOffset value) {
    if (value == _offset) return;
    if (attached) _offset.removeListener(_onScroll);
    _offset = value;
    if (attached) _offset.addListener(_onScroll);
    markNeedsLayout();
  }

  EdgeInsets _padding;
  set padding(EdgeInsets value) {
    if (value == _padding) return;
    _padding = value;
    markNeedsLayout();
  }

  bool _autoResize;
  set autoResize(bool value) {
    if (value == _autoResize) return;
    _autoResize = value;
    markNeedsLayout();
  }

  set textStyle(TerminalStyle value) {
    if (value == _painter.textStyle) return;
    _painter.textStyle = value;
    _clearLineLayers();
    markNeedsLayout();
  }

  set textScaler(TextScaler value) {
    if (value == _painter.textScaler) return;
    _painter.textScaler = value;
    _clearLineLayers();
    markNeedsLayout();
  }

  set theme(TerminalTheme value) {
    if (value == _painter.theme) return;
    _painter.theme = value;
    _clearLineLayers();
    markNeedsPaint();
  }

  FocusNode _focusNode;
  set focusNode(FocusNode value) {
    if (value == _focusNode) return;
    if (attached) _focusNode.removeListener(_onFocusChange);
    _focusNode = value;
    if (attached) _focusNode.addListener(_onFocusChange);
    markNeedsPaint();
  }

  TerminalCursorType _cursorType;
  set cursorType(TerminalCursorType value) {
    if (value == _cursorType) return;
    _cursorType = value;
    markNeedsPaint();
  }

  bool _alwaysShowCursor;
  set alwaysShowCursor(bool value) {
    if (value == _alwaysShowCursor) return;
    _alwaysShowCursor = value;
    markNeedsPaint();
  }

  bool _cursorBlink;
  set cursorBlink(bool value) {
    if (value == _cursorBlink) return;
    _cursorBlink = value;
    if (attached) {
      _restartBlinkTimer();
    } else {
      _cursorBlinkPhase = true;
    }
    markNeedsPaint();
  }

  int _cursorBlinkPeriodMs;
  set cursorBlinkPeriodMs(int value) {
    if (value == _cursorBlinkPeriodMs) return;
    _cursorBlinkPeriodMs = value;
    if (attached && _cursorBlink) {
      _restartBlinkTimer();
    }
  }

  bool _cursorBlinkPhase = true;
  Timer? _blinkTimer;

  EditableRectCallback? _onEditableRect;
  set onEditableRect(EditableRectCallback? value) {
    if (value == _onEditableRect) return;
    _onEditableRect = value;
    markNeedsLayout();
  }

  String? _composingText;
  set composingText(String? value) {
    if (value == _composingText) return;
    _composingText = value;
    markNeedsPaint();
    if (value != null && value.isNotEmpty) {
      _scheduleNotifyEditableRect();
    }
  }

  TerminalLinkMode _linkMode;
  set linkMode(TerminalLinkMode value) {
    if (value == _linkMode) return;
    _linkMode = value;
    markNeedsPaint();
  }

  Offset? _hoverPosition;

  /// Where the mouse is, in the coordinates of this render object.
  set hoverPosition(Offset? value) {
    final previous = _hoverPosition;
    _hoverPosition = value;
    if (_linkMode != TerminalLinkMode.underlineOnHover) return;
    final before = previous == null ? null : linkAt(previous);
    final after = value == null ? null : linkAt(value);
    if (before?.begin != after?.begin || before?.end != after?.end) {
      markNeedsPaint();
    }
  }

  TerminalSize? _viewportSize;

  final TerminalPainter _painter;

  // Each row keeps its display list and composited layer. Moving a row while
  // scrolling does not invoke TerminalPainter again.
  static const _maxLineLayers = 192;
  final _lineLayers = <BufferLine, _CachedLineLayer>{};
  final _clipLayer = LayerHandle<ClipRectLayer>();

  /// Number of rows recorded since this render object was created.
  @visibleForTesting
  int debugRecordedLineCount = 0;

  @visibleForTesting
  int debugPaintedLineCount = 0;

  void _removeLineLayer(BufferLine line) {
    final handle = _lineLayers.remove(line);
    if (handle != null) handle.handle.layer = null;
  }

  void _clearLineLayers() {
    for (final handle in _lineLayers.values) {
      handle.handle.layer = null;
    }
    _lineLayers.clear();
  }

  OffsetLayer _layerForLine(BufferLine line) {
    final cached = _lineLayers.remove(line);
    if (cached != null && cached.matches(line)) {
      _lineLayers[line] = cached;
      return cached.handle.layer!;
    }
    if (cached != null) cached.handle.layer = null;
    final bounds = Rect.fromLTWH(
        0, 0, line.length * _painter.cellSize.width, _painter.cellSize.height);
    final recorder = PictureRecorder();
    final canvas = Canvas(recorder, bounds);
    debugPaintedLineCount++;
    _painter.paintLine(canvas, Offset.zero, line);
    final pictureLayer = PictureLayer(bounds)
      ..picture = recorder.endRecording()
      ..isComplexHint = true;
    final layer = OffsetLayer()..append(pictureLayer);
    _lineLayers[line] = _CachedLineLayer(line, layer);
    debugRecordedLineCount++;
    while (_lineLayers.length > _maxLineLayers) {
      _removeLineLayer(_lineLayers.keys.first);
    }
    return layer;
  }

  var _stickToBottom = true;
  bool _editableRectUpdateScheduled = false;
  bool _wasUsingAltBuffer = false;
  int _colorOverridesVersion = 0;

  void _onScroll() {
    final lineHeight = _painter.cellSize.height;
    _stickToBottom = (_maxScrollExtent - _offset.pixels).abs() < lineHeight / 2;
    markNeedsPaint();
    // The caret does not need to follow history scrolling unless an IME is
    // composing. Avoid two platform text-input messages on every scroll frame.
    if (_isComposingText) _scheduleNotifyEditableRect();
  }

  void _onFocusChange() {
    if (_terminal.reportFocusMode) {
      _terminal.onOutput?.call(_focusNode.hasFocus ? '\x1b[I' : '\x1b[O');
    }
    markNeedsPaint();
    if (_focusNode.hasFocus) _scheduleNotifyEditableRect();
  }

  void _onTerminalChange() {
    final colorVersion = _terminal.colorOverridesVersion;
    if (colorVersion != _colorOverridesVersion) {
      _colorOverridesVersion = colorVersion;
      _painter.clearColorCache();
      _clearLineLayers();
    }
    final usingAlt = _terminal.isUsingAltBuffer;
    if (usingAlt != _wasUsingAltBuffer) {
      _wasUsingAltBuffer = usingAlt;
      // Always snap to the bottom when switching buffers.
      // Do NOT jumpTo(0) here: the new _effectiveScrollPixels logic makes the
      // alt buffer render at the scroll-bottom (stickToBottom position), so a
      // forced jump to 0 would briefly show the oldest main-buffer history.
      _stickToBottom = true;
    }
    if (!_terminal.isScreenAheadOfHistory) {
      _controller.clearSelectionIfChanged(_terminal.buffer.lines);
    }
    // Show cursor at the new position immediately when typing/output arrives.
    _cursorBlinkPhase = true;
    markNeedsLayout();
    markNeedsPaint();
    _scheduleNotifyEditableRect();
  }

  void _onControllerUpdate() {
    markNeedsLayout();
  }

  @override
  final isRepaintBoundary = true;

  void _restartBlinkTimer() {
    _blinkTimer?.cancel();
    _blinkTimer = null;
    if (!_cursorBlink) {
      _cursorBlinkPhase = true;
      return;
    }
    _cursorBlinkPhase = true;
    _blinkTimer = Timer.periodic(
      Duration(milliseconds: _cursorBlinkPeriodMs),
      (_) {
        _cursorBlinkPhase = !_cursorBlinkPhase;
        markNeedsPaint();
      },
    );
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _wasUsingAltBuffer = _terminal.isUsingAltBuffer;
    _colorOverridesVersion = _terminal.colorOverridesVersion;
    _offset.addListener(_onScroll);
    _terminal.addListener(_onTerminalChange);
    _controller.addListener(_onControllerUpdate);
    _focusNode.addListener(_onFocusChange);
    _restartBlinkTimer();
  }

  @override
  void detach() {
    _blinkTimer?.cancel();
    _blinkTimer = null;
    super.detach();
    _offset.removeListener(_onScroll);
    _terminal.removeListener(_onTerminalChange);
    _controller.removeListener(_onControllerUpdate);
    _focusNode.removeListener(_onFocusChange);
  }

  @override
  void dispose() {
    _clearLineLayers();
    _clipLayer.layer = null;
    super.dispose();
  }

  @override
  bool hitTestSelf(Offset position) {
    return true;
  }

  @override
  void systemFontsDidChange() {
    _painter.clearFontCache();
    _clearLineLayers();
    super.systemFontsDidChange();
  }

  @override
  void performLayout() {
    size = constraints.biggest;

    _updateViewportSize();

    _updateScrollOffset();

    if (_stickToBottom) {
      _offset.correctBy(_maxScrollExtent - _offset.pixels);
    }
  }

  /// Total height of the terminal in pixels. Includes scrollback buffer.
  ///
  /// When in alt buffer, we use the main buffer's line count so the Scrollable
  /// has scrollable range for history (like xterm/tabby: scrolling while in
  /// alt buffer shows the main-buffer session history).
  double get _terminalHeight {
    final buf =
        _terminal.isUsingAltBuffer ? _terminal.mainBuffer : _terminal.buffer;
    return buf.lines.length * _painter.cellSize.height;
  }

  /// Current scroll position in pixels (smooth sub-line scrolling).
  double get _scrollPixels => _offset.pixels;

  /// Effective scroll offset used for painting.
  ///
  /// When in alt buffer AND stuck to the bottom: return 0 so the alt buffer
  /// content is rendered from its own line 0 (the TUI fills the viewport).
  /// Otherwise (normal mode OR scrolled into main-buffer history): return the
  /// real pixel offset so the correct main-buffer lines are painted.
  double get _effectiveScrollPixels {
    if (_terminal.isUsingAltBuffer && _stickToBottom) {
      return 0.0;
    }
    return _scrollPixels;
  }

  /// The height of a terminal line in pixels. This includes the line spacing.
  /// Height of the entire terminal is expected to be a multiple of this value.
  double get lineHeight => _painter.cellSize.height;

  /// Top-left of [row] in this render object's paint coordinates.
  Offset _cellTopLeft(int col, int row) {
    return Offset(
      col * _painter.cellSize.width,
      row * _painter.cellSize.height + _lineOffset,
    );
  }

  /// Get the top-left corner of the cell at [cellOffset] in pixels.
  Offset getOffset(CellOffset cellOffset) {
    return _cellTopLeft(cellOffset.x, cellOffset.y);
  }

  /// Get the [CellOffset] of the cell that [offset] is in.
  CellOffset getCellOffset(Offset offset) {
    final x = offset.dx;
    final y = offset.dy - _padding.top + _effectiveScrollPixels;
    final row = y ~/ _painter.cellSize.height;
    final col = x ~/ _painter.cellSize.width;
    return CellOffset(
      col.clamp(0, _terminal.viewWidth - 1),
      row.clamp(0, _terminal.buffer.lines.length - 1),
    );
  }

  /// Selects entire words in the terminal that contains [from] and [to].
  void selectWord(Offset from, [Offset? to]) {
    final fromOffset = getCellOffset(from);
    final fromBoundary = _terminal.buffer.getWordBoundary(fromOffset);
    if (fromBoundary == null) return;
    if (to == null) {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromBoundary.begin),
        _terminal.buffer.createAnchorFromOffset(fromBoundary.end),
        mode: SelectionMode.line,
      );
    } else {
      final toOffset = getCellOffset(to);
      final toBoundary = _terminal.buffer.getWordBoundary(toOffset);
      if (toBoundary == null) return;
      final range = fromBoundary.merge(toBoundary);
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(range.begin),
        _terminal.buffer.createAnchorFromOffset(range.end),
        mode: SelectionMode.line,
      );
    }
  }

  /// Selects characters in the terminal that starts from [from] to [to]. At
  /// least one cell is selected even if [from] and [to] are same.
  void selectCharacters(Offset from, [Offset? to]) {
    final fromPosition = getCellOffset(from);
    selectCharactersFromCellOffset(
      fromPosition,
      to == null ? null : getCellOffset(to),
    );
  }

  /// Selects characters in the terminal from a stable buffer cell offset.
  /// Useful while autoscrolling, where the original screen offset no longer
  /// maps to the same buffer line after the viewport moves.
  void selectCharactersFromCellOffset(CellOffset fromPosition,
      [CellOffset? toPosition]) {
    if (toPosition == null) {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromPosition),
        _terminal.buffer.createAnchorFromOffset(fromPosition),
      );
    } else {
      if (toPosition.x >= fromPosition.x) {
        toPosition = CellOffset(toPosition.x + 1, toPosition.y);
      }
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromPosition),
        _terminal.buffer.createAnchorFromOffset(toPosition),
      );
    }
  }

  /// Send a mouse event at [offset] with [button] being currently in [buttonState].
  bool mouseEvent(
    TerminalMouseButton button,
    TerminalMouseButtonState buttonState,
    Offset offset, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
    bool motion = false,
  }) {
    final cell = getCellOffset(offset);
    // Programs count rows from the top of the screen, below any history.
    final row = cell.y - _terminal.buffer.scrollBack;
    return _terminal.mouseInput(
      button,
      buttonState,
      CellOffset(cell.x, row.clamp(0, _terminal.viewHeight - 1)),
      shift: shift,
      alt: alt,
      ctrl: ctrl,
      motion: motion,
      pixelX: offset.dx.round(),
      pixelY: offset.dy.round(),
    );
  }

  /// [localToGlobal] must not run during layout; defer to after the frame.
  void _scheduleNotifyEditableRect() {
    if (_onEditableRect == null || _editableRectUpdateScheduled || !attached) {
      return;
    }
    _editableRectUpdateScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _editableRectUpdateScheduled = false;
      if (!attached || !hasSize) return;
      _notifyEditableRect();
    });
  }

  void _notifyEditableRect() {
    final cursor = localToGlobal(cursorOffset);

    final rect = Rect.fromLTRB(
      cursor.dx,
      cursor.dy,
      size.width,
      cursor.dy + _painter.cellSize.height,
    );

    final caretRect = cursor & _painter.cellSize;

    _onEditableRect?.call(rect, caretRect);
  }

  /// Update the viewport size in cells based on the current widget size in
  /// pixels.
  void _updateViewportSize() {
    syncViewportSize();
  }

  /// Recomputes the current viewport size and optionally re-sends it to the
  /// terminal even when the cell dimensions are unchanged.
  void syncViewportSize({bool forceResize = false}) {
    if (size <= _painter.cellSize) {
      return;
    }

    final viewportSize = TerminalSize(
      size.width ~/ _painter.cellSize.width,
      _viewportHeight ~/ _painter.cellSize.height,
    );

    final sizeChanged = _viewportSize != viewportSize;
    _viewportSize = viewportSize;

    if (sizeChanged || forceResize) {
      _clearLineLayers();
      _resizeTerminalIfNeeded();
    }
  }

  /// Notify the underlying terminal that the viewport size has changed.
  void _resizeTerminalIfNeeded() {
    if (_autoResize && _viewportSize != null) {
      _terminal.resize(
        _viewportSize!.width,
        _viewportSize!.height,
        _painter.cellSize.width.round(),
        _painter.cellSize.height.round(),
      );
    }
  }

  /// Update the scroll offset based on the current terminal state. This should
  /// be called in [performLayout] after the viewport size has been updated.
  void _updateScrollOffset() {
    _offset.applyViewportDimension(_viewportHeight);
    _offset.applyContentDimensions(0, _maxScrollExtent);
  }

  bool get _isComposingText {
    return _composingText != null && _composingText!.isNotEmpty;
  }

  bool get _shouldShowCursor {
    return _terminal.cursorVisibleMode || _alwaysShowCursor || _isComposingText;
  }

  bool get _paintCursorNow {
    if (!_shouldShowCursor) return false;
    if (!_cursorBlink || !_focusNode.hasFocus) return true;
    return _cursorBlinkPhase;
  }

  double get _viewportHeight {
    return size.height - _padding.vertical;
  }

  double get _maxScrollExtent {
    final maxExtent = _terminalHeight - _viewportHeight;

    final lineHeight = _painter.cellSize.height;
    final adjustedMaxExtent = (maxExtent / lineHeight).ceil() * lineHeight;

    return max(0.0, adjustedMaxExtent);
  }

  double get _lineOffset {
    return -_effectiveScrollPixels + _padding.top;
  }

  /// The offset of the cursor from the top left corner of this render object.
  Offset get cursorOffset {
    return getOffset(
      CellOffset(
        _terminal.buffer.cursorX,
        _terminal.buffer.absoluteCursorY,
      ),
    );
  }

  Size get cellSize {
    return _painter.cellSize;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _clipLayer.layer = context.pushClipRect(
      true,
      offset,
      Offset.zero & size,
      _paint,
      oldLayer: _clipLayer.layer,
    );
  }

  void _paint(PaintingContext context, Offset offset) {
    var canvas = context.canvas;

    // When the user has scrolled up from the alt-buffer bottom into main-buffer
    // history, render the main buffer at the current scroll position instead of
    // the alt buffer.  At stickToBottom (the default while in alt buffer),
    // always render the alt buffer so the TUI app fills the viewport.
    final isScrollingHistory = _isScrollingHistory;
    final lines = _shownBuffer.lines;

    final charHeight = _painter.cellSize.height;

    final firstLineOffset = _effectiveScrollPixels - _padding.top;
    final lastLineOffset =
        _effectiveScrollPixels + size.height - _padding.bottom;

    final firstLine = (firstLineOffset / charHeight).floor();
    final lastLine = (lastLineOffset / charHeight).ceil() - 1;

    final effectFirstLine = firstLine.clamp(0, lines.length - 1);
    final effectLastLine = lastLine.clamp(0, lines.length - 1);

    // Highlights (e.g. search hits) paint beneath the cached line layers.
    if (!isScrollingHistory) {
      _paintHighlights(
        context,
        offset,
        canvas,
        _controller.highlights,
        effectFirstLine,
        effectLastLine,
      );
    }

    for (var i = effectFirstLine; i <= effectLastLine; i++) {
      final layer = _layerForLine(lines[i]);
      layer.offset = offset + _cellTopLeft(0, i);
      context.addLayer(layer);
    }
    canvas = context.canvas;

    // Selection paints over the cached line layers with inverted effective
    // colors so selected text stays readable even over explicit ANSI cell
    // backgrounds, without invalidating cached row layers while dragging.
    if (!isScrollingHistory && _controller.selection != null) {
      _paintSelection(
        context,
        offset,
        canvas,
        _controller.selection!,
        effectFirstLine,
        effectLastLine,
      );
    }

    _paintLinks(canvas, offset, effectFirstLine, effectLastLine);

    // Cursor and composing text only make sense when showing the active buffer.
    if (!isScrollingHistory) {
      if (_terminal.buffer.absoluteCursorY >= effectFirstLine &&
          _terminal.buffer.absoluteCursorY <= effectLastLine) {
        if (_isComposingText) {
          _paintComposingText(canvas, offset + cursorOffset);
        }

        if (_paintCursorNow) {
          _painter.paintCursor(
            canvas,
            offset + cursorOffset,
            cursorType: _cursorType,
            hasFocus: _focusNode.hasFocus,
          );
        }
      }
    }
  }

  bool get _isScrollingHistory => _terminal.isUsingAltBuffer && !_stickToBottom;

  /// The buffer whose rows are on screen.
  Buffer get _shownBuffer =>
      _isScrollingHistory ? _terminal.mainBuffer : _terminal.buffer;

  /// The link at [position], or null if there is none or links are disabled.
  TerminalLink? linkAt(Offset position) {
    if (_linkMode == TerminalLinkMode.disabled || !hasSize) return null;
    // [getCellOffset] clamps to the buffer, which would let the blank space
    // around the text count as the nearest cell.
    if (!(Offset.zero & size).contains(position)) return null;
    final buffer = _shownBuffer;
    final cellSize = _painter.cellSize;
    final x = position.dx ~/ cellSize.width;
    final y = (position.dy - _lineOffset) ~/ cellSize.height;
    if (x >= buffer.viewWidth || y < 0 || y >= buffer.lines.length) return null;

    final cell = CellOffset(x, y);
    for (final link in TerminalLinkDetector.scan(
      buffer,
      y,
      hyperlinks: _terminal.hyperlinks,
    ).links) {
      if (link.contains(cell)) return link;
    }
    return null;
  }

  /// Links are drawn over the rows rather than into them: a row's layer is
  /// reused while its cells are unchanged, but whether it holds part of a link
  /// also depends on the rows it is wrapped with.
  void _paintLinks(Canvas canvas, Offset offset, int firstLine, int lastLine) {
    switch (_linkMode) {
      case TerminalLinkMode.disabled:
        return;
      case TerminalLinkMode.underlineOnHover:
        final position = _hoverPosition;
        final link = position == null ? null : linkAt(position);
        if (link != null) {
          _paintLink(canvas, offset, link, firstLine, lastLine);
        }
      case TerminalLinkMode.underline:
        final buffer = _shownBuffer;
        var row = firstLine;
        while (row <= lastLine) {
          final scan = TerminalLinkDetector.scan(
            buffer,
            row,
            hyperlinks: _terminal.hyperlinks,
          );
          for (final link in scan.links) {
            _paintLink(canvas, offset, link, firstLine, lastLine);
          }
          row = scan.lastRow + 1;
        }
    }
  }

  (int, int)? _selectionBoundsForLine(int line) {
    if (_isScrollingHistory) return null;
    final selection = _controller.selection;
    if (selection == null) return null;
    final normalized = selection.normalized;
    if (line < normalized.begin.y || line > normalized.end.y) return null;
    for (final segment in normalized.toSegments()) {
      if (segment.line == line) {
        final start = segment.start ?? 0;
        final end = segment.end ?? _terminal.viewWidth;
        if (end > start) return (start, end);
        return null;
      }
      if (segment.line > line) break;
    }
    return null;
  }

  void _paintLink(
    Canvas canvas,
    Offset offset,
    TerminalLink link,
    int firstLine,
    int lastLine,
  ) {
    final buffer = _shownBuffer;
    for (var y = link.begin.y; y <= link.end.y; y++) {
      if (y < firstLine || y > lastLine) continue;
      final sel = _selectionBoundsForLine(y);
      _painter.paintLinkUnderline(
        canvas,
        offset + _cellTopLeft(0, y),
        buffer.lines[y],
        y == link.begin.y ? link.begin.x : 0,
        y == link.end.y ? link.end.x : buffer.viewWidth,
        selectionStart: sel?.$1,
        selectionEnd: sel?.$2,
      );
    }
  }

  /// Paints the text that is currently being composed in IME to [canvas] at
  /// [offset]. [offset] is usually the cursor position.
  void _paintComposingText(Canvas canvas, Offset offset) {
    final composingText = _composingText;
    if (composingText == null) {
      return;
    }

    final style = _painter.textStyle.toTextStyle(
      color: _painter.resolveForegroundColor(_terminal.cursor.foreground),
      backgroundColor: _painter.effectiveBackground,
      underline: true,
    );

    final builder = ParagraphBuilder(
      _painter.textStyle.toParagraphStyle(
        color: style.color,
        backgroundColor: style.backgroundColor,
        underline: true,
      ),
    );
    builder.addPlaceholder(
      offset.dx,
      _painter.cellSize.height,
      PlaceholderAlignment.middle,
    );
    builder.pushStyle(
      style.getTextStyle(textScaler: _painter.textScaler),
    );
    builder.addText(composingText);

    final paragraph = builder.build();
    paragraph.layout(ParagraphConstraints(width: size.width));

    canvas.drawParagraph(paragraph, Offset(0, offset.dy));
  }

  void _paintSelection(
    PaintingContext context,
    Offset paintOffset,
    Canvas canvas,
    BufferRange selection,
    int firstLine,
    int lastLine,
  ) {
    final lines = _terminal.buffer.lines;
    final cellWidth = _painter.cellSize.width;
    final visible = <({
      int line,
      int start,
      int end,
      Offset lineOffset,
      double left,
      double right,
      double top,
      double bottom,
    })>[];

    for (final segment in selection.toSegments()) {
      if (segment.line < 0) {
        continue;
      }

      if (segment.line >= lines.length) {
        break;
      }

      if (segment.line < firstLine) {
        continue;
      }

      if (segment.line > lastLine) {
        break;
      }

      final start = segment.start ?? 0;
      final end = segment.end ?? _terminal.viewWidth;
      if (end <= start) continue;

      final lineOffset = paintOffset + _cellTopLeft(0, segment.line);
      final nextLineTop = (paintOffset + _cellTopLeft(0, segment.line + 1)).dy;
      visible.add((
        line: segment.line,
        start: start,
        end: end,
        lineOffset: lineOffset,
        left: lineOffset.dx + start * cellWidth,
        right: lineOffset.dx + end * cellWidth,
        top: lineOffset.dy,
        bottom: nextLineTop,
      ));
    }

    if (visible.isEmpty) return;

    _painter.paintSelectionBackground(
      canvas,
      [
        for (final seg in visible)
          (
            line: seg.line,
            left: seg.left,
            right: seg.right,
            top: seg.top,
            bottom: seg.bottom,
          ),
      ],
    );

    for (final seg in visible) {
      _painter.paintSelectionSegment(
        canvas,
        seg.lineOffset,
        lines[seg.line],
        seg.start,
        seg.end,
        bottom: seg.bottom,
        paintBackground: false,
      );
    }
  }

  void _paintHighlights(
    PaintingContext context,
    Offset paintOffset,
    Canvas canvas,
    List<TerminalHighlight> highlights,
    int firstLine,
    int lastLine,
  ) {
    for (var highlight in _controller.highlights) {
      final range = highlight.range?.normalized;

      if (range == null ||
          range.begin.y > lastLine ||
          range.end.y < firstLine) {
        continue;
      }

      for (var segment in range.toSegments()) {
        if (segment.line < firstLine) {
          continue;
        }

        if (segment.line > lastLine) {
          break;
        }

        _paintSegment(paintOffset, canvas, segment, highlight.color);
      }
    }
  }

  @pragma('vm:prefer-inline')
  void _paintSegment(
    Offset paintOffset,
    Canvas canvas,
    BufferSegment segment,
    Color color,
  ) {
    final start = segment.start ?? 0;
    final end = segment.end ?? _terminal.viewWidth;

    _painter.paintHighlight(
      canvas,
      paintOffset + _cellTopLeft(start, segment.line),
      end - start,
      color,
    );
  }
}

/// Validate against the actual packed cells, including styles and blank cells.
/// BufferLine.data is mutable and can be written by native imports as well as
/// the Dart parser, so object identity or a consumed dirty-row set is not a
/// sufficient cache key. This also works with multiple views of one terminal.
class _CachedLineLayer {
  _CachedLineLayer(BufferLine line, OffsetLayer layer)
      : handle = LayerHandle(layer),
        cells = Uint32List.fromList(
            Uint32List.sublistView(line.data, 0, line.length * 5));

  final LayerHandle<OffsetLayer> handle;
  final Uint32List cells;

  bool matches(BufferLine line) {
    if (cells.length != line.length * 5) return false;
    final current = line.data;
    for (var i = 0; i < cells.length; i++) {
      if (cells[i] != current[i]) return false;
    }
    return true;
  }
}
