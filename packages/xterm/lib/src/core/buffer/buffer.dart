import 'dart:math' show max, min;

import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/buffer/range_line.dart';
import 'package:xterm/src/core/buffer/range.dart';
import 'package:xterm/src/core/cell.dart';
import 'package:xterm/src/core/charset.dart';
import 'package:xterm/src/core/cursor.dart';
import 'package:xterm/src/core/reflow.dart';
import 'package:xterm/src/core/state.dart';
import 'package:xterm/src/utils/circular_buffer.dart';
import 'package:xterm/src/utils/unicode_v11.dart';

class Buffer {
  final TerminalState terminal;

  final int maxLines;

  final bool isAltBuffer;

  /// Characters that break selection when calling [getWordBoundary]. If null,
  /// defaults to [defaultWordSeparators].
  final Set<int>? wordSeparators;

  Buffer(
    this.terminal, {
    required this.maxLines,
    required this.isAltBuffer,
    this.wordSeparators,
  }) {
    for (int i = 0; i < terminal.viewHeight; i++) {
      lines.push(_newEmptyLine());
    }

    resetVerticalMargins();
  }

  int _cursorX = 0;

  int _cursorY = 0;

  late int _marginTop;

  late int _marginBottom;

  var _savedCursorX = 0;

  var _savedCursorY = 0;

  final _savedCursorStyle = CursorStyle();

  final charset = Charset();

  /// Width of the viewport in columns. Also the index of the last column.
  int get viewWidth => terminal.viewWidth;

  /// Height of the viewport in rows. Also the index of the last line.
  int get viewHeight => terminal.viewHeight;

  /// lines of the buffer. the length of [lines] should always be equal or
  /// greater than [viewHeight].
  late final lines = IndexAwareCircularBuffer<BufferLine>(maxLines);

  /// Total number of lines in the buffer. Always equal or greater than
  /// [viewHeight].
  int get height => lines.length;

  /// Horizontal position of the cursor relative to the top-left cornor of the
  /// screen, starting from 0.
  int get cursorX => _cursorX.clamp(0, terminal.viewWidth - 1);

  /// Vertical position of the cursor relative to the top-left cornor of the
  /// screen, starting from 0.
  int get cursorY => _cursorY;

  /// Index of the first line in the scroll region.
  int get marginTop => _marginTop;

  /// Index of the last line in the scroll region.
  int get marginBottom => _marginBottom;

  /// The number of lines above the viewport.
  int get scrollBack => height - viewHeight;

  /// Vertical position of the cursor relative to the top of the buffer,
  /// starting from 0.
  int get absoluteCursorY => _cursorY + scrollBack;

  /// Absolute index of the first line in the scroll region.
  int get absoluteMarginTop => _marginTop + scrollBack;

  /// Absolute index of the last line in the scroll region.
  int get absoluteMarginBottom => _marginBottom + scrollBack;

  /// Writes data to the _terminal. Terminal sequences or special characters are
  /// not interpreted and directly added to the buffer.
  ///
  /// See also: [Terminal.write]
  void write(String text) {
    for (var char in text.runes) {
      writeChar(char);
    }
  }

  /// Writes a single character to the _terminal. Escape sequences or special
  /// characters are not interpreted and directly added to the buffer.
  ///
  /// See also: [Terminal.writeChar]
  void writeChar(int codePoint) {
    // U+FE0F (VS16) / U+FE0E (VS15) select emoji vs text presentation for the
    // character they follow. Per UTS#51 terminal practice (iTerm2 parity) the
    // selector retro-adjusts the width of the base cell: emoji presentation
    // takes two cells, text presentation takes one. They never occupy a cell
    // themselves.
    if (codePoint == 0xFE0F || codePoint == 0xFE0E) {
      if (terminal.widthPolicy.honorsVariationSelectors) {
        _applyVariationSelector(codePoint);
      }
      return;
    }

    codePoint = charset.translate(codePoint);

    final cellWidth = terminal.widthPolicy.widthOf(codePoint);
    if (cellWidth == 0) return;

    var writeWidth = cellWidth;
    if (writeWidth > terminal.viewWidth) {
      // A one-column terminal cannot represent a double-width glyph.
      writeWidth = 1;
    }

    if (_cursorX >= terminal.viewWidth) {
      if (terminal.autoWrapMode) {
        index();
        setCursorX(0);
        currentLine.isWrapped = true;
      } else {
        // Stay on the right margin and overwrite the last cell; DECAWM off
        // must not feed a new line or scroll the screen.
        setCursorX(terminal.viewWidth - 1);
      }
    }

    if (_cursorX + writeWidth > terminal.viewWidth) {
      if (terminal.autoWrapMode) {
        index();
        setCursorX(0);
        currentLine.isWrapped = true;
      } else {
        writeWidth = terminal.viewWidth - _cursorX;
      }
    }

    final line = currentLine;
    // Line width can lag behind viewWidth when output is flushed before layout
    // resize completes; grow the line instead of indexing past its end.
    if (_cursorX >= line.length) {
      line.resize(terminal.viewWidth);
    }

    // A cursor-addressed TUI may update the trailing cell of a previously
    // written wide glyph (for example, replace the second cell of an emoji
    // with an ASCII character).  A terminal cell grid must then remove the
    // leading cell as well; otherwise that old glyph remains visible even
    // though the application has redrawn the logical position.
    if (_cursorX > 0 && line.getWidth(_cursorX - 1) == 2) {
      line.eraseCell(_cursorX - 1, _cellStyleForMutation());
    }
    // Conversely, replacing the leading cell of a wide glyph with a narrow
    // character must clear its trailing placeholder and attributes.
    if (writeWidth != 2 &&
        line.getWidth(_cursorX) == 2 &&
        _cursorX + 1 < line.length) {
      line.eraseCell(_cursorX + 1, _cellStyleForMutation());
    }
    line.setCell(_cursorX, codePoint, writeWidth, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);

    if (_cursorX < viewWidth) {
      _cursorX++;
    }

    if (writeWidth == 2) {
      // Write a blank placeholder for the right column of the wide char.
      // writeChar(0) would early-return because wcwidth(0)==0, so write directly.
      if (_cursorX < viewWidth) {
        if (_cursorX >= line.length) {
          line.resize(terminal.viewWidth);
        }
        line.setCell(_cursorX, 0, 0, _cellStyleForMutation());
        terminal.markDirtyRow(_cursorY);
        _cursorX++;
      }
    }
  }

  /// The line at the current cursor position.
  BufferLine get currentLine {
    return lines[absoluteCursorY];
  }

  /// Applies a VS16 (emoji) / VS15 (text) presentation selector to the cell
  /// the cursor just passed, retro-adjusting its width. Anything that is not
  /// an Extended_Pictographic base with the selector-applicable width is
  /// ignored — the selector never occupies a cell itself.
  void _applyVariationSelector(int selector) {
    final line = currentLine;

    if (selector == 0xFE0F) {
      if (_cursorX == 0 || _cursorX >= viewWidth) return;
      final baseX = _cursorX - 1;
      if (baseX >= line.length) return;
      final base = line.getCodePoint(baseX);
      if (base == 0 ||
          line.getWidth(baseX) != 1 ||
          !isExtendedPictographic(base)) {
        return;
      }
      // Widen the base and write the trailing placeholder under the current
      // style, mirroring how writeChar lays out a wide character.
      line.setContent(baseX, base | (2 << CellContent.widthShift));
      if (_cursorX >= line.length) {
        line.resize(terminal.viewWidth);
      }
      line.setCell(_cursorX, 0, 0, _cellStyleForMutation());
      _cursorX++;
      terminal.markDirtyRow(_cursorY);
      return;
    }

    // VS15: narrow the wide base the cursor just passed. Normally the cursor
    // sits two cells past the base (its placeholder in between); a wide char
    // written at the last column leaves the cursor one cell past with no
    // placeholder.
    var baseX = _cursorX - 2;
    if (baseX < 0 || baseX >= line.length || line.getWidth(baseX) != 2) {
      if (_cursorX != viewWidth) return;
      baseX = _cursorX - 1;
      if (baseX < 0 || baseX >= line.length || line.getWidth(baseX) != 2) {
        return;
      }
    }
    final base = line.getCodePoint(baseX);
    if (base == 0 || !isExtendedPictographic(base)) return;

    line.setContent(baseX, base | (1 << CellContent.widthShift));
    if (baseX + 1 < viewWidth && baseX + 1 < line.length) {
      line.eraseCell(baseX + 1, _cellStyleForMutation());
    }
    _cursorX = baseX + 1;
    terminal.markDirtyRow(_cursorY);
  }

  void backspace() {
    if (_cursorX == 0 && currentLine.isWrapped) {
      currentLine.isWrapped = false;
      moveCursor(viewWidth - 1, -1);
    } else if (_cursorX == viewWidth) {
      moveCursor(-2, 0);
    } else {
      moveCursor(-1, 0);
    }
  }

  /// Erases the viewport from the cursor position to the end of the buffer,
  /// including the cursor position.
  void eraseDisplayFromCursor() {
    eraseLineFromCursor();

    for (var i = absoluteCursorY + 1; i < height; i++) {
      final line = lines[i];
      line.isWrapped = false;
      line.eraseRange(0, viewWidth, _cellStyleForMutation());
    }
    terminal.markDirtyRows(_cursorY, viewHeight - 1);
  }

  /// Erases the viewport from the top-left corner to the cursor, including the
  /// cursor.
  void eraseDisplayToCursor() {
    eraseLineToCursor();

    for (var i = 0; i < _cursorY; i++) {
      final line = lines[i + scrollBack];
      line.isWrapped = false;
      line.eraseRange(0, viewWidth, _cellStyleForMutation());
    }
    terminal.markDirtyRows(0, _cursorY);
  }

  /// Erases the whole viewport.
  void eraseDisplay() {
    for (var i = 0; i < viewHeight; i++) {
      final line = lines[i + scrollBack];
      line.isWrapped = false;
      line.eraseRange(0, viewWidth, _cellStyleForMutation());
    }
    terminal.markDirtyRows(0, viewHeight - 1);
  }

  /// Erases the line from the cursor to the end of the line, including the
  /// cursor position.
  void eraseLineFromCursor() {
    currentLine.isWrapped = false;
    if (_cursorX < viewWidth) _breakWrapIntoNextLine();
    currentLine.eraseRange(_cursorX, viewWidth, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);
  }

  /// Erases the line from the start of the line to the cursor, including the
  /// cursor.
  void eraseLineToCursor() {
    currentLine.isWrapped = false;
    currentLine.eraseRange(0, _cursorX, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);
  }

  /// Erases the line at the current cursor position.
  void eraseLine() {
    currentLine.isWrapped = false;
    _breakWrapIntoNextLine();
    currentLine.eraseRange(0, viewWidth, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);
  }

  /// Erases [count] cells starting at the cursor position.
  void eraseChars(int count) {
    final start = _cursorX;
    if (start < viewWidth && start + count >= viewWidth) {
      _breakWrapIntoNextLine();
    }
    currentLine.eraseRange(start, start + count, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);
  }

  /// Marks the line below the cursor as no longer continuing the current one.
  /// Called when the end of the current line is erased.
  void _breakWrapIntoNextLine() {
    final next = absoluteCursorY + 1;
    if (next < height) {
      lines[next].isWrapped = false;
    }
  }

  void scrollDown(int lines) {
    final regionHeight = absoluteMarginBottom - absoluteMarginTop + 1;
    lines = min(lines, regionHeight);
    if (lines <= 0) return;

    for (var i = absoluteMarginBottom; i >= absoluteMarginTop + lines; i--) {
      this.lines[i] = this.lines.swap(i - lines, _newEmptyLine());
    }

    for (var i = 0; i < lines; i++) {
      this.lines[absoluteMarginTop + i] = _newEmptyLine();
    }
    terminal.markDirtyRows(_marginTop, _marginBottom);
  }

  void scrollUp(int lines) {
    final regionHeight = absoluteMarginBottom - absoluteMarginTop + 1;
    lines = min(lines, regionHeight);
    if (lines <= 0) return;

    for (var i = absoluteMarginTop; i <= absoluteMarginBottom - lines; i++) {
      this.lines[i] = this.lines.swap(i + lines, _newEmptyLine());
    }

    for (var i = 0; i < lines; i++) {
      this.lines[absoluteMarginBottom - i] = _newEmptyLine();
    }
    terminal.markDirtyRows(_marginTop, _marginBottom);
  }

  /// https://vt100.net/docs/vt100-ug/chapter3.html#IND IND – Index
  ///
  /// ESC D
  ///
  /// [index] causes the active position to move downward one line without
  /// changing the column position. If the active position is at the bottom
  /// margin, a scroll up is performed.
  void index() {
    if (isInVerticalMargin) {
      if (_cursorY == _marginBottom) {
        if (marginTop == 0 && !isAltBuffer) {
          lines.insert(absoluteMarginBottom + 1, _newEmptyLine());
          terminal.markDirtyRows(0, viewHeight - 1);
        } else {
          scrollUp(1);
        }
      } else {
        moveCursorY(1);
      }
      return;
    }

    // the cursor is not in the scrollable region
    if (_cursorY >= viewHeight - 1) {
      // we are at the bottom
      if (isAltBuffer) {
        scrollUp(1);
      } else {
        lines.push(_newEmptyLine());
        terminal.markDirtyRows(0, viewHeight - 1);
      }
    } else {
      // there're still lines so we simply move cursor down.
      moveCursorY(1);
    }
  }

  void lineFeed() {
    index();
    if (terminal.lineFeedMode) {
      setCursorX(0);
    }
  }

  /// https://terminalguide.namepad.de/seq/a_esc_cm/
  void reverseIndex() {
    if (isInVerticalMargin) {
      if (_cursorY == _marginTop) {
        scrollDown(1);
      } else {
        moveCursorY(-1);
      }
    } else {
      moveCursorY(-1);
    }
  }

  void cursorGoForward() {
    _cursorX = min(_cursorX + 1, viewWidth);
  }

  void setCursorX(int cursorX) {
    _cursorX = cursorX.clamp(0, viewWidth - 1);
  }

  void setCursorY(int cursorY) {
    _cursorY = cursorY.clamp(0, viewHeight - 1);
  }

  void moveCursorX(int offset) {
    setCursorX(_cursorX + offset);
  }

  void moveCursorY(int offset) {
    setCursorY(_cursorY + offset);
  }

  void setCursor(int cursorX, int cursorY) {
    var maxCursorY = viewHeight - 1;

    if (terminal.originMode) {
      cursorY += _marginTop;
      maxCursorY = _marginBottom;
    }

    _cursorX = cursorX.clamp(0, viewWidth - 1);
    _cursorY = cursorY.clamp(0, maxCursorY);
  }

  void moveCursor(int offsetX, int offsetY) {
    final cursorX = _cursorX + offsetX;
    final cursorY = _cursorY + offsetY;
    setCursor(cursorX, cursorY);
  }

  /// Clears the DECSC save slot (ESC 7). Used when entering the alt screen so a
  /// stale save from a prior session cannot be restored by DECRC (ESC 8).
  void resetSavedCursor() {
    _savedCursorX = 0;
    _savedCursorY = 0;
    _savedCursorStyle.reset();
  }

  /// Save cursor position, charmap and text attributes.
  ///
  /// When [TerminalCompat.altDecScRcPositionOnly] is set in the alt buffer,
  /// only coordinates are saved (vim uses DECSC/DECRC for motion).
  void saveCursor() {
    _savedCursorX = _cursorX;
    _savedCursorY = _cursorY;
    if (!isAltBuffer || !terminal.compat.altDecScRcPositionOnly) {
      _savedCursorStyle.foreground = terminal.cursor.foreground;
      _savedCursorStyle.background = terminal.cursor.background;
      _savedCursorStyle.attrs = terminal.cursor.attrs;
      charset.save();
    }
  }

  /// Restore cursor position, charmap and text attributes.
  ///
  /// When [TerminalCompat.altDecScRcPositionOnly] is set in the alt buffer,
  /// only coordinates are restored.
  void restoreCursor() {
    _cursorX = _savedCursorX;
    _cursorY = _savedCursorY;
    if (!isAltBuffer || !terminal.compat.altDecScRcPositionOnly) {
      terminal.cursor.foreground = _savedCursorStyle.foreground;
      terminal.cursor.background = _savedCursorStyle.background;
      terminal.cursor.attrs = _savedCursorStyle.attrs;
      charset.restore();
    } else {
      // Position-only DECRC: clear attrs so stale SGR (e.g. underline left on
      // the cursor from a status-bar draw) cannot leak into the next write.
      // Apps that need a specific SGR after DECRC will re-apply it explicitly.
      terminal.cursor.attrs = 0;
    }
  }

  /// Cursor style for writes, inserts, deletes, and erases in this buffer.
  ///
  /// When [TerminalCompat.altStripUnderlineOnWrite] is enabled in the alt
  /// buffer, underline is not stored on cells (vim cursor SGR desync).
  CursorStyle _cellStyleForMutation() {
    final style = terminal.cursor;
    if (!isAltBuffer ||
        !terminal.compat.altStripUnderlineOnWrite ||
        (style.attrs & CellAttr.underline) == 0) {
      return style;
    }
    return CursorStyle(
      foreground: style.foreground,
      background: style.background,
      attrs: style.attrs & ~CellAttr.underline,
    );
  }

  /// Sets the vertical scrolling margin to [top] and [bottom].
  /// Both values must be between 0 and [viewHeight] - 1.
  void setVerticalMargins(int top, int bottom) {
    _marginTop = top.clamp(0, viewHeight - 1);
    _marginBottom = bottom.clamp(0, viewHeight - 1);

    _marginTop = min(_marginTop, _marginBottom);
    _marginBottom = max(_marginTop, _marginBottom);
  }

  bool get isInVerticalMargin {
    return _cursorY >= _marginTop && _cursorY <= _marginBottom;
  }

  void resetVerticalMargins() {
    setVerticalMargins(0, viewHeight - 1);
  }

  void deleteChars(int count) {
    final start = _cursorX.clamp(0, viewWidth);
    count = min(count, viewWidth - start);
    if (count <= 0 || start >= currentLine.length) return;
    currentLine.removeCells(start, count, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);
  }

  /// Remove all lines above the top of the viewport.
  void clearScrollback() {
    if (height <= viewHeight) {
      return;
    }

    lines.trimStart(scrollBack);
    terminal.markDirtyRows(0, viewHeight - 1);
  }

  /// Clears the viewport and scrollback buffer. Then fill with empty lines.
  void clear() {
    lines.clear();
    for (int i = 0; i < viewHeight; i++) {
      lines.push(_newEmptyLine());
    }
    // A freshly activated alternate screen starts at the home position.
    // Keeping the cursor from the previous alternate-screen session makes
    // applications that only redraw changed regions (Claude Code on ConPTY,
    // for example) render their next frame from the middle of the screen.
    _cursorX = 0;
    _cursorY = 0;
    resetVerticalMargins();
    resetSavedCursor();
    terminal.markDirtyRows(0, viewHeight - 1);
  }

  void insertBlankChars(int count) {
    currentLine.insertCells(_cursorX, count, _cellStyleForMutation());
    terminal.markDirtyRow(_cursorY);
  }

  void insertLines(int count) {
    if (!isInVerticalMargin) {
      return;
    }

    setCursorX(0);

    // Number of lines from the cursor to the bottom of the scrollable region
    // including the cursor itself.
    final linesBelow = absoluteMarginBottom - absoluteCursorY + 1;

    // Number of empty lines to insert.
    final linesToInsert = min(count, linesBelow);

    // Number of lines to move up.
    final linesToMove = linesBelow - linesToInsert;

    for (var i = 0; i < linesToMove; i++) {
      final index = absoluteMarginBottom - i;
      lines[index] = lines.swap(index - linesToInsert, _newEmptyLine());
    }

    for (var i = linesToMove; i < linesToInsert; i++) {
      lines[absoluteCursorY + i] = _newEmptyLine();
    }
    terminal.markDirtyRows(_cursorY, _marginBottom);
  }

  /// Remove [count] lines starting at the current cursor position. Lines below
  /// the removed lines are shifted up. This only affects the scrollable region.
  /// Lines outside the scrollable region are not affected.
  void deleteLines(int count) {
    if (!isInVerticalMargin) {
      return;
    }

    setCursorX(0);

    count = min(count, absoluteMarginBottom - absoluteCursorY + 1);

    final linesToMove = absoluteMarginBottom - absoluteCursorY + 1 - count;

    for (var i = 0; i < linesToMove; i++) {
      final index = absoluteCursorY + i;
      lines[index] = lines.swap(index + count, _newEmptyLine());
    }

    for (var i = 0; i < count; i++) {
      lines[absoluteMarginBottom - i] = _newEmptyLine();
    }
    terminal.markDirtyRows(_cursorY, _marginBottom);
  }

  void resize(int oldWidth, int oldHeight, int newWidth, int newHeight) {
    // 1. Adjust the height.
    if (newHeight > oldHeight) {
      // Grow larger
      for (var i = 0; i < newHeight - oldHeight; i++) {
        if (newHeight > lines.length) {
          lines.push(_newEmptyLine(newWidth));
        } else {
          _cursorY++;
        }
      }
    } else {
      // Shrink smaller
      for (var i = 0; i < oldHeight - newHeight; i++) {
        if (_cursorY > newHeight - 1) {
          _cursorY--;
        } else {
          lines.pop();
        }
      }
    }

    // Ensure cursor is within the screen.
    _cursorX = _cursorX.clamp(0, newWidth - 1);
    _cursorY = _cursorY.clamp(0, newHeight - 1);

    // 2. Adjust the width.
    if (newWidth != oldWidth) {
      if (terminal.reflowEnabled && !isAltBuffer) {
        // Anchor the cursor before reflow. reflow() reparents anchors as it
        // splits/joins wrapped lines, so the anchor follows the cursor's
        // logical row to its new physical index. Without this, _cursorY would
        // stay at its old viewport-relative row while the buffer's row count
        // changed, leaving the cursor on a different physical line — visible
        // as a row offset after split→collapse on PowerShell/ConPTY.
        final cursorAbsY = _cursorY + (lines.length - newHeight);
        CellAnchor? cursorAnchor;
        if (cursorAbsY >= 0 && cursorAbsY < lines.length) {
          cursorAnchor = lines[cursorAbsY].createAnchor(_cursorX);
        }

        final reflowResult = reflow(lines, oldWidth, newWidth);

        while (reflowResult.length < newHeight) {
          reflowResult.add(_newEmptyLine(newWidth));
        }

        lines.replaceWith(reflowResult);

        if (cursorAnchor != null && cursorAnchor.attached) {
          final newScrollBack = lines.length - newHeight;
          _cursorY = (cursorAnchor.y - newScrollBack).clamp(0, newHeight - 1);
          _cursorX = cursorAnchor.x.clamp(0, newWidth - 1);
        }
        cursorAnchor?.dispose();
      } else {
        lines.forEach((item) => item.resize(newWidth));
      }
    }
  }

  /// Create a new [CellAnchor] at the specified [x] and [y] coordinates.
  CellAnchor createAnchor(int x, int y) {
    return lines[y].createAnchor(x);
  }

  /// Create a new [CellAnchor] at the specified [x] and [y] coordinates.
  CellAnchor createAnchorFromOffset(CellOffset offset) {
    return lines[offset.y].createAnchor(offset.x);
  }

  CellAnchor createAnchorFromCursor() {
    return createAnchor(cursorX, absoluteCursorY);
  }

  /// Create a new empty [BufferLine] with the current [viewWidth] if [width]
  /// is not specified.
  BufferLine _newEmptyLine([int? width]) {
    final line = BufferLine(width ?? viewWidth);
    return line;
  }

  static final defaultWordSeparators = <int>{
    0,
    r' '.codeUnitAt(0),
    r'.'.codeUnitAt(0),
    r':'.codeUnitAt(0),
    r'-'.codeUnitAt(0),
    r'\'.codeUnitAt(0),
    r'"'.codeUnitAt(0),
    r'*'.codeUnitAt(0),
    r'+'.codeUnitAt(0),
    r'/'.codeUnitAt(0),
    r'\'.codeUnitAt(0),
  };

  BufferRangeLine? getWordBoundary(CellOffset position) {
    var separators = wordSeparators ?? defaultWordSeparators;
    if (position.y >= lines.length) {
      return null;
    }

    var line = lines[position.y];
    var start = position.x;
    var end = position.x;

    do {
      if (start == 0) {
        break;
      }
      final char = line.getCodePoint(start - 1);
      if (separators.contains(char)) {
        break;
      }
      start--;
    } while (true);

    do {
      if (end >= viewWidth) {
        break;
      }
      final char = line.getCodePoint(end);
      if (separators.contains(char)) {
        break;
      }
      end++;
    } while (true);

    if (start == end) {
      return null;
    }

    return BufferRangeLine(
      CellOffset(start, position.y),
      CellOffset(end, position.y),
    );
  }

  /// Get the plain text content of the buffer including the scrollback.
  /// Accepts an optional [range] to get a specific part of the buffer.
  String getText([BufferRange? range]) {
    range ??= BufferRangeLine(
      CellOffset(0, 0),
      CellOffset(viewWidth - 1, height - 1),
    );

    range = range.normalized;

    final builder = StringBuffer();

    for (var segment in range.toSegments()) {
      if (segment.line < 0 || segment.line >= height) {
        continue;
      }
      final line = lines[segment.line];
      if (!(segment.line == range.begin.y ||
          segment.line == 0 ||
          line.isWrapped)) {
        builder.write("\n");
      }
      builder.write(
        line.getText(segment.start, segment.end, terminal.graphemes),
      );

      // The selection runs on into a soft-wrapped continuation, so blank cells
      // at the end of this line separate words rather than pad it.
      final next = segment.line + 1;
      if (segment.end == null && next < height && lines[next].isWrapped) {
        builder.write(' ' * _blankTailLength(line, lines[next], segment.start));
      }
    }

    return builder.toString();
  }

  /// The number of blank cells between the content of [line], or [start] if
  /// that is further right, and the end of the line, which [next] continues.
  int _blankTailLength(BufferLine line, BufferLine next, int? start) {
    var end = min(line.length, viewWidth);
    final contentEnd = line.getTrimmedLength(end);
    // A wide character that did not fit leaves one column unused.
    if (contentEnd < end && next.length > 0 && next.getWidth(0) == 2) {
      end--;
    }
    return max(0, end - max(contentEnd, start ?? 0));
  }

  /// Returns a debug representation of the buffer.
  @override
  String toString() {
    final builder = StringBuffer();
    final lineNumberLength = lines.length.toString().length;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];

      builder.write('${i.toString().padLeft(lineNumberLength)}: |${lines[i]}|');

      if (line.isWrapped) {
        builder.write(' (⏎)');
      }

      builder.write('\n');
    }

    return builder.toString();
  }
}
