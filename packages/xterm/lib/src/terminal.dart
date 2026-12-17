import 'dart:convert';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:xterm/src/base/observable.dart';
import 'package:xterm/src/core/buffer/buffer.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/cursor.dart';
import 'package:xterm/src/core/escape/emitter.dart';
import 'package:xterm/src/core/escape/handler.dart';
import 'package:xterm/src/core/escape/parser.dart';
import 'package:xterm/src/core/input/handler.dart';
import 'package:xterm/src/core/input/keys.dart';
import 'package:xterm/src/core/mouse/button.dart';
import 'package:xterm/src/core/mouse/button_state.dart';
import 'package:xterm/src/core/mouse/handler.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/core/platform.dart';
import 'package:xterm/src/core/state.dart';
import 'package:xterm/src/core/terminal_compat.dart';
import 'package:xterm/src/core/terminal_capabilities.dart';
import 'package:xterm/src/core/tabs.dart';
import 'package:xterm/src/core/width_policy.dart';
import 'package:xterm/src/utils/ascii.dart';
import 'package:xterm/src/utils/circular_buffer.dart';

/// [Terminal] is an interface to interact with command line applications. It
/// translates escape sequences from the application into updates to the
/// [buffer] and events such as [onTitleChange] or [onBell], as well as
/// translating user input into escape sequences that the application can
/// understand.
/// A semantic command boundary recorded from OSC 133 / 633 shell integration.
/// Row indices are relative to the active main buffer (`scrollback + screen`),
/// or `-1` when unset or scrolled out of history.
class ShellCommandBlock {
  const ShellCommandBlock({
    required this.promptRow,
    required this.commandRow,
    required this.outputRow,
    required this.endRow,
    this.exitCode,
  });

  final int promptRow;
  final int commandRow;
  final int outputRow;
  final int endRow;
  final int? exitCode;

  bool get isCompleted => endRow >= 0;

  @override
  bool operator ==(Object other) =>
      other is ShellCommandBlock &&
      promptRow == other.promptRow &&
      commandRow == other.commandRow &&
      outputRow == other.outputRow &&
      endRow == other.endRow &&
      exitCode == other.exitCode;

  @override
  int get hashCode =>
      Object.hash(promptRow, commandRow, outputRow, endRow, exitCode);
}

class Terminal with Observable implements TerminalState, EscapeHandler {
  /// The number of lines that the scrollback buffer can hold. If the buffer
  /// exceeds this size, the lines at the top of the buffer will be removed.
  final int maxLines;

  /// Function that is called when the program requests the terminal to ring
  /// the bell. If not set, the terminal will do nothing.
  void Function()? onBell;

  /// Function that is called when the program requests the terminal to change
  /// the title of the window to [title].
  void Function(String title)? onTitleChange;

  /// Function that is called when the program requests the terminal to change
  /// the icon of the window. [icon] is the name of the icon.
  void Function(String icon)? onIconChange;

  /// Function that is called when the terminal emits data to the underlying
  /// program. This is typically caused by user inputs from [textInput],
  /// [keyInput], [mouseInput], or [paste].
  void Function(String data)? onOutput;

  /// OSC 7: called when the shell reports its current working directory URI.
  void Function(String uri)? onWorkingDirectoryChange;

  /// OSC 52 write: called when the program requests a clipboard write.
  /// [data] is the decoded UTF-8 clipboard content.
  void Function(String data)? onClipboardWrite;

  /// OSC 52 read: called when the program queries clipboard contents.
  /// The handler should respond via [onOutput] with
  /// `\x1b]52;c;<base64data>\x07`.
  void Function()? onClipboardRead;

  /// Function that is called when the dimensions of the terminal change.
  void Function(int width, int height, int pixelWidth, int pixelHeight)?
      onResize;

  /// The [TerminalInputHandler] used by this terminal. [defaultInputHandler] is
  /// used when not specified. User of this class can provide their own
  /// implementation of [TerminalInputHandler] or extend [defaultInputHandler]
  /// with [CascadeInputHandler].
  TerminalInputHandler? inputHandler;

  TerminalMouseHandler? mouseHandler;

  /// The callback that is called when the terminal receives a unrecognized
  /// escape sequence.
  void Function(String code, List<String> args)? onPrivateOSC;

  /// Flag to toggle os specific behaviors.
  final TerminalTargetPlatform platform;

  /// vim / strict DEC compatibility toggles (alt buffer scroll, DECSC/DECRC).
  @override
  final TerminalCompat compat;

  /// Cell-width semantics for newly written characters. The object itself is
  /// mutable so hosts can change width settings on live terminals.
  @override
  final TerminalWidthPolicy widthPolicy;

  /// Facts used when responding to terminal queries.
  TerminalCapabilities capabilities;

  /// Characters that break selection when double clicking. If not set, the
  /// [Buffer.defaultWordSeparators] will be used.
  final Set<int>? wordSeparators;

  Terminal({
    this.maxLines = 1000,
    this.onBell,
    this.onTitleChange,
    this.onIconChange,
    this.onOutput,
    this.onResize,
    this.platform = TerminalTargetPlatform.unknown,
    this.compat = TerminalCompat.vim,
    TerminalWidthPolicy? widthPolicy,
    this.capabilities = const TerminalCapabilities(),
    this.inputHandler = defaultInputHandler,
    this.mouseHandler = defaultMouseHandler,
    this.onPrivateOSC,
    this.reflowEnabled = true,
    this.wordSeparators,
  }) : widthPolicy = widthPolicy ?? TerminalWidthPolicy();

  late final _parser = EscapeParser(this);

  final _emitter = const EscapeEmitter();

  late var _buffer = _mainBuffer;

  late final _mainBuffer = Buffer(
    this,
    maxLines: maxLines,
    isAltBuffer: false,
    wordSeparators: wordSeparators,
  );

  late final _altBuffer = Buffer(
    this,
    maxLines: maxLines,
    isAltBuffer: true,
    wordSeparators: wordSeparators,
  );

  final _tabStops = TabStops();

  /// The last character written to the buffer. Used to implement some escape
  /// sequences that repeat the last character.
  var _precedingCodepoint = 0;

  // Every complete DA (Device Attributes) query receives a reply. PTYs are
  // byte streams, and Fish issues multiple consecutive DA queries while it
  // initializes its prompt; suppressing one leaves the shell unable to read
  // input.
  /* TerminalState */

  int _viewWidth = 80;

  int _viewHeight = 24;

  final _cursorStyle = CursorStyle();

  bool _insertMode = false;

  bool _lineFeedMode = false;

  bool _cursorKeysMode = false;

  bool _reverseDisplayMode = false;

  bool _originMode = false;

  bool _autoWrapMode = true;

  MouseMode _mouseMode = MouseMode.none;

  MouseReportMode _mouseReportMode = MouseReportMode.normal;

  bool _cursorBlinkMode = false;

  bool _cursorVisibleMode = true;

  bool _appKeypadMode = false;

  bool _reportFocusMode = false;

  bool _altBufferMouseScrollMode = false;

  bool _bracketedPasteMode = false;

  int _kittyKeyboardFlags = 0;

  int _modifyOtherKeys = 0;

  bool _mousePixelMode = false;

  /// DECSCUSR cursor shape: 0=default, 1=blink-block, 2=steady-block,
  /// 3=blink-underline, 4=steady-underline, 5=blink-bar, 6=steady-bar.
  int _decscusrShape = 0;

  /// Raw DECSCUSR Ps value set by the application. 0 means "default / not set".
  int get decscusrShape => _decscusrShape;

  /* State getters */

  /// Number of cells in a terminal row.
  @override
  int get viewWidth => _viewWidth;

  /// Number of rows in this terminal.
  @override
  int get viewHeight => _viewHeight;

  @override
  CursorStyle get cursor => _cursorStyle;

  @override
  bool get insertMode => _insertMode;

  @override
  bool get lineFeedMode => _lineFeedMode;

  @override
  bool get cursorKeysMode => _cursorKeysMode;

  @override
  bool get reverseDisplayMode => _reverseDisplayMode;

  @override
  bool get originMode => _originMode;

  @override
  bool get autoWrapMode => _autoWrapMode;

  @override
  MouseMode get mouseMode => _mouseMode;

  @override
  MouseReportMode get mouseReportMode => _mouseReportMode;

  @override
  bool get cursorBlinkMode => _cursorBlinkMode;

  @override
  bool get cursorVisibleMode => _cursorVisibleMode;

  @override
  bool get appKeypadMode => _appKeypadMode;

  @override
  bool get reportFocusMode => _reportFocusMode;

  @override
  bool get altBufferMouseScrollMode => _altBufferMouseScrollMode;

  @override
  bool get bracketedPasteMode => _bracketedPasteMode;

  @override
  int get kittyKeyboardFlags => _kittyKeyboardFlags;

  @override
  int get modifyOtherKeys => _modifyOtherKeys;

  @override
  bool get mousePixelMode => _mousePixelMode;

  void setKittyKeyboardFlags(int flags) {
    _kittyKeyboardFlags = flags & 0x1f;
  }

  void setModifyOtherKeys(int level) {
    _modifyOtherKeys = level.clamp(0, 3);
  }

  void setMousePixelMode(bool enabled) {
    _mousePixelMode = enabled;
  }

  /// Current active buffer of the terminal. This is initially [mainBuffer] and
  /// can be switched back and forth from [altBuffer] to [mainBuffer] when
  /// the underlying program requests it.
  Buffer get buffer => _buffer;

  Buffer get mainBuffer => _mainBuffer;

  Buffer get altBuffer => _altBuffer;

  bool get isUsingAltBuffer => _buffer == _altBuffer;

  final Map<int, String> _hyperlinks = {};

  /// OSC 8 targets interned by the native core, keyed by one-based id.
  Map<int, String> get hyperlinks => _hyperlinks;

  void setHyperlink(int id, String uri) {
    _hyperlinks[id] = uri;
  }

  void clearHyperlinks() {
    _hyperlinks.clear();
  }

  final Map<int, String> _graphemes = {};

  /// Grapheme clusters (combining marks, variation selectors, ZWJ sequences)
  /// interned by the native core, keyed by one-based id.
  Map<int, String> get graphemes => _graphemes;

  void setGrapheme(int id, String text) {
    _graphemes[id] = text;
  }

  void clearGraphemes() {
    _graphemes.clear();
  }

  List<ShellCommandBlock> _shellCommandBlocks = const [];

  /// Semantic command blocks populated from OSC 133 / 633 shell integration.
  List<ShellCommandBlock> get shellCommandBlocks => _shellCommandBlocks;

  void setShellCommandBlocks(List<ShellCommandBlock> blocks) {
    _shellCommandBlocks = List<ShellCommandBlock>.unmodifiable(blocks);
  }

  /// Returns the nearest prompt row strictly above [fromRow], or null.
  int? previousPromptRow(int fromRow) {
    for (var i = _shellCommandBlocks.length - 1; i >= 0; i--) {
      final row = _shellCommandBlocks[i].promptRow;
      if (row >= 0 && row < fromRow) return row;
    }
    return null;
  }

  /// Returns the nearest prompt row strictly below [fromRow], or null.
  int? nextPromptRow(int fromRow) {
    for (final block in _shellCommandBlocks) {
      if (block.promptRow > fromRow) return block.promptRow;
    }
    return null;
  }

  /// Extracts the text output of [block] from [mainBuffer].
  String commandBlockOutput(ShellCommandBlock block) {
    final start = block.outputRow >= 0 ? block.outputRow : block.commandRow;
    if (start < 0 || start >= mainBuffer.lines.length) return '';
    final exclusiveEnd = block.endRow >= 0
        ? block.endRow.clamp(start, mainBuffer.lines.length)
        : mainBuffer.lines.length;
    final lines = <String>[];
    for (var row = start; row < exclusiveEnd; row++) {
      lines.add(mainBuffer.lines[row].getText(null, null, _graphemes).trimRight());
    }
    return lines.join('\n').trimRight();
  }

  final Map<int, int> _paletteOverrides = {};

  /// OSC 4 palette overrides keyed by palette index, as 0xRRGGBB values.
  Map<int, int> get paletteOverrides => _paletteOverrides;

  int? foregroundOverride;

  int? backgroundOverride;

  int? cursorOverride;

  /// Monotonic counter incremented whenever OSC 4/10/11/12 overrides change,
  /// so painters and layer caches can invalidate cached glyphs and lines.
  int colorOverridesVersion = 0;

  /// Applies the native core's 259 color override words. `0xffffffff` means
  /// "use the theme value".
  void setColorOverrides(List<int> values) {
    if (values.length != 259) return;
    final next = <int, int>{};
    for (var index = 0; index < 256; index++) {
      final value = values[index];
      if (value != 0xffffffff) next[index] = value & 0xffffff;
    }
    var same = next.length == _paletteOverrides.length;
    if (same) {
      for (final entry in next.entries) {
        if (_paletteOverrides[entry.key] != entry.value) {
          same = false;
          break;
        }
      }
    }
    int? resolve(int value) => value == 0xffffffff ? null : value & 0xffffff;
    final foreground = resolve(values[256]);
    final background = resolve(values[257]);
    final cursor = resolve(values[258]);
    if (same &&
        foreground == foregroundOverride &&
        background == backgroundOverride &&
        cursor == cursorOverride) {
      return;
    }
    _paletteOverrides
      ..clear()
      ..addAll(next);
    foregroundOverride = foreground;
    backgroundOverride = background;
    cursorOverride = cursor;
    colorOverridesVersion++;
    notifyListeners();
  }

  /// Lines of the active buffer.
  IndexAwareCircularBuffer<BufferLine> get lines => _buffer.lines;

  final _dirtyRows = <int>{};

  @override
  void markDirtyRow(int row) {
    if (row < 0 || row >= viewHeight) return;
    _dirtyRows.add(row);
  }

  @override
  void markDirtyRows(int start, int end) {
    final first = start.clamp(0, viewHeight - 1);
    final last = end.clamp(0, viewHeight - 1);
    if (first > last) return;
    for (var row = first; row <= last; row++) {
      _dirtyRows.add(row);
    }
  }

  List<int> takeDirtyRows() {
    final rows = _dirtyRows.toList()..sort();
    _dirtyRows.clear();
    return rows;
  }

  /// Whether the terminal performs reflow when the viewport size changes or
  /// simply truncates lines. true by default.
  @override
  bool reflowEnabled;

  /// Writes the data from the underlying program to the terminal. Calling this
  /// updates the states of the terminal and emits events such as [onBell] or
  /// [onTitleChange] when the escape sequences in [data] request it.
  void write(String data) {
    _parser.write(data);
    notifyListeners();
  }

  static const _cellAttributesWord = 2;

  /// Bit 24 of a packed row's first attribute word, set by the native core
  /// when that row soft-wraps into the next one.
  static const _packedRowContinuesBit = 1 << 24;

  /// Bits 25-31 of a packed history row's first attribute word: the number of
  /// screen rows that stayed in place below the scroll region when the row left
  /// the screen.
  static const _packedFixedRowsShift = 25;

  /// The bits of the attribute word that describe the row, not the cell.
  static const _packedRowMetadataMask = 0xff << 24;

  var _historyTailContinues = false;

  /// True while the screen from an external engine is newer than the imported
  /// history, so that lines are not yet where their text now belongs.
  bool get isScreenAheadOfHistory => _isScreenAheadOfHistory;
  var _isScreenAheadOfHistory = false;

  /// Replaces visible screen rows with cells produced by an external terminal
  /// engine. [packedCells] uses five uint32 values per cell in BufferLine
  /// order: foreground, background, attributes, encoded content, underline.
  ///
  /// This is the renderer bridge for native terminal engines. It deliberately
  /// bypasses the Dart escape parser: the external engine is authoritative and
  /// this object supplies input mapping, selection, and the existing painter.
  void applyPackedScreen({
    required Uint32List packedCells,
    required int columns,
    required int rows,
    required int cursorColumn,
    required int cursorRow,
    required bool usingAlternateScreen,
    int dirtyRowStart = 0,
    int? dirtyRowEnd,
    bool historyPending = false,
  }) {
    const wordsPerCell = 5;
    if (columns != _viewWidth || rows != _viewHeight) {
      throw ArgumentError(
        'Native screen dimensions ${columns}x$rows do not match '
        'terminal dimensions ${_viewWidth}x$_viewHeight.',
      );
    }
    final requiredWords = columns * rows * wordsPerCell;
    if (packedCells.length < requiredWords) {
      throw ArgumentError.value(
        packedCells.length,
        'packedCells',
        'requires at least $requiredWords words',
      );
    }

    final target = usingAlternateScreen ? _altBuffer : _mainBuffer;
    final switched = !identical(_buffer, target);
    _buffer = target;
    final first = switched ? 0 : dirtyRowStart.clamp(0, rows - 1);
    final last =
        switched ? rows - 1 : (dirtyRowEnd ?? rows - 1).clamp(first, rows - 1);
    final visibleStart = target.scrollBack;
    final wordsPerRow = columns * wordsPerCell;
    for (var row = first; row <= last; row++) {
      final line = target.lines[visibleStart + row];
      // A complete snapshot remains the authority. Compare every candidate
      // row, including cleared cells and style-only changes, before copying.
      // Never depend on the dirty interval from only the last PTY chunk.
      final source = row * wordsPerRow;
      // The first cell's attribute word carries a "this row continues on the
      // next row" marker. Row N+1 is therefore the wrapped one.
      final continues = packedCells[source + _cellAttributesWord] &
              _packedRowContinuesBit !=
          0;
      if (row + 1 < rows) {
        target.lines[visibleStart + row + 1].isWrapped = continues;
      }
      var changed = false;
      for (var word = 0; word < wordsPerRow; word++) {
        var packed = packedCells[source + word];
        if (word == _cellAttributesWord) packed &= ~_packedRowMetadataMask;
        if (line.data[word] != packed) {
          changed = true;
          break;
        }
      }
      if (!changed) continue;
      line.data.setRange(
        0,
        wordsPerRow,
        packedCells,
        source,
      );
      line.data[_cellAttributesWord] &= ~_packedRowMetadataMask;
      markDirtyRow(row);
    }
    target.setCursor(cursorColumn, cursorRow);
    _isScreenAheadOfHistory = historyPending;
    notifyListeners();
  }

  /// Imports main-buffer scrollback rows produced by an external engine.
  ///
  /// With [replace] false the rows are the ones that have scrolled off the
  /// screen since the last import. The buffer scrolls to match, so that lines
  /// keep their identity, and anchors such as the selection stay on their text.
  /// The screen rows are stale until the next [applyPackedScreen].
  /// With [replace] true the retained history is rebuilt, which is
  /// used after resize, erase-scrollback, or when the renderer missed more
  /// rows than the native ring still retains.
  void applyPackedHistory({
    required Uint32List packedRows,
    required int columns,
    required int rowCount,
    required bool replace,
  }) {
    const wordsPerCell = 5;
    if (columns != _viewWidth) {
      throw ArgumentError(
        'Native history width $columns does not match terminal width $_viewWidth.',
      );
    }
    final wordsPerRow = columns * wordsPerCell;
    final requiredWords = rowCount * wordsPerRow;
    if (packedRows.length < requiredWords) {
      throw ArgumentError.value(
        packedRows.length,
        'packedRows',
        'requires at least $requiredWords words',
      );
    }

    bool continuesAt(int row) =>
        packedRows[row * wordsPerRow + _cellAttributesWord] &
            _packedRowContinuesBit !=
        0;

    BufferLine importRow(int row, BufferLine line, {required bool wrapped}) {
      line.isWrapped = wrapped;
      line.data.setRange(0, wordsPerRow, packedRows, row * wordsPerRow);
      line.data[_cellAttributesWord] &= ~_packedRowMetadataMask;
      return line;
    }

    if (replace) {
      final lines = <BufferLine>[
        for (var row = 0; row < rowCount; row++)
          importRow(
            row,
            BufferLine(columns),
            wrapped: row > 0 && continuesAt(row - 1),
          ),
        for (var row = 0; row < _viewHeight; row++) BufferLine(columns),
      ];
      // The first screen row continues the last history row.
      if (rowCount > 0) lines[rowCount].isWrapped = continuesAt(rowCount - 1);
      _mainBuffer.lines.replaceWith(lines);
      _historyTailContinues = rowCount > 0 && continuesAt(rowCount - 1);
      return;
    }

    for (var row = 0; row < rowCount; row++) {
      final fixedRows = min(
        packedRows[row * wordsPerRow + _cellAttributesWord] >>
            _packedFixedRowsShift,
        _viewHeight - 1,
      );
      // Open a blank line at the bottom of the region that scrolled, which
      // turns the line holding the top screen row into the newest history row.
      _mainBuffer.lines.insert(
        _mainBuffer.height - fixedRows,
        BufferLine(columns),
      );
      // There is no history to fill if the buffer only holds the screen.
      if (_mainBuffer.scrollBack == 0) continue;
      importRow(
        row,
        _mainBuffer.lines[_mainBuffer.scrollBack - 1]..resize(columns),
        wrapped: row == 0 ? _historyTailContinues : continuesAt(row - 1),
      );
    }
    if (rowCount > 0) {
      _historyTailContinues = continuesAt(rowCount - 1);
      _mainBuffer.lines[_mainBuffer.scrollBack].isWrapped =
          _historyTailContinues;
      markDirtyRows(0, _viewHeight - 1);
    }
  }

  /// Synchronizes input/render modes owned by an external parser.
  void applyExternalModes({
    required bool insertMode,
    required bool lineFeedMode,
    required bool cursorKeysMode,
    required bool reverseDisplayMode,
    required bool originMode,
    required bool autoWrapMode,
    required MouseMode mouseMode,
    required MouseReportMode mouseReportMode,
    required bool cursorBlinkMode,
    required bool cursorVisibleMode,
    required bool appKeypadMode,
    required bool reportFocusMode,
    required bool altBufferMouseScrollMode,
    required bool bracketedPasteMode,
    required int cursorShape,
  }) {
    _insertMode = insertMode;
    _lineFeedMode = lineFeedMode;
    _cursorKeysMode = cursorKeysMode;
    _reverseDisplayMode = reverseDisplayMode;
    _originMode = originMode;
    _autoWrapMode = autoWrapMode;
    _mouseMode = mouseMode;
    _mouseReportMode = mouseReportMode;
    _cursorBlinkMode = cursorBlinkMode;
    _cursorVisibleMode = cursorVisibleMode;
    _appKeypadMode = appKeypadMode;
    _reportFocusMode = reportFocusMode;
    _altBufferMouseScrollMode = altBufferMouseScrollMode;
    _bracketedPasteMode = bracketedPasteMode;
    _decscusrShape = cursorShape;
  }

  /// Removes [attributes] from cells already stored in the active buffer.
  ///
  /// SGR reset sequences only affect future writes. This is intended for host
  /// recovery when a misbehaving application has repainted existing cells
  /// with a leaked text attribute before exiting.
  void clearBufferTextAttributes(int attributes) {
    if (attributes == 0) return;
    for (var row = 0; row < _buffer.lines.length; row++) {
      final line = _buffer.lines[row];
      for (var column = 0; column < line.length; column++) {
        final current = line.getAttributes(column);
        if (current & attributes != 0) {
          line.setAttributes(column, current & ~attributes);
        }
      }
    }
    notifyListeners();
  }

  /// Sends a key event to the underlying program.
  ///
  /// See also:
  /// - [charInput]
  /// - [textInput]
  /// - [paste]
  bool keyInput(
    TerminalKey key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
  }) {
    final output = inputHandler?.call(
      TerminalKeyboardEvent(
        key: key,
        shift: shift,
        alt: alt,
        ctrl: ctrl,
        state: this,
        altBuffer: isUsingAltBuffer,
        platform: platform,
      ),
    );

    if (output != null) {
      onOutput?.call(output);
      return true;
    }

    return false;
  }

  /// Similary to [keyInput], but takes a character as input instead of a
  /// [TerminalKey].
  ///
  /// See also:
  /// - [keyInput]
  /// - [textInput]
  /// - [paste]
  bool charInput(
    int charCode, {
    bool alt = false,
    bool ctrl = false,
  }) {
    if (ctrl) {
      // a(97) ~ z(122)
      if (charCode >= Ascii.a && charCode <= Ascii.z) {
        final output = charCode - Ascii.a + 1;
        onOutput?.call(String.fromCharCode(output));
        return true;
      }

      // [(91) ~ _(95)
      if (charCode >= Ascii.openBracket && charCode <= Ascii.underscore) {
        final output = charCode - Ascii.openBracket + 27;
        onOutput?.call(String.fromCharCode(output));
        return true;
      }
    }

    if (alt && platform != TerminalTargetPlatform.macos) {
      if (charCode >= Ascii.a && charCode <= Ascii.z) {
        final code = charCode - Ascii.a + 65;
        final input = [0x1b, code];
        onOutput?.call(String.fromCharCodes(input));
        return true;
      }
    }

    return false;
  }

  /// Sends regular text input to the underlying program.
  ///
  /// See also:
  /// - [keyInput]
  /// - [charInput]
  /// - [paste]
  void textInput(String text) {
    onOutput?.call(text);
  }

  /// Similar to [textInput], except that when the program tells the terminal
  /// that it supports [bracketedPasteMode], the text is wrapped in escape
  /// sequences to indicate that it is a paste operation. Prefer this method
  /// over [textInput] when pasting text.
  ///
  /// See also:
  /// - [textInput]
  void paste(String text) {
    if (_bracketedPasteMode) {
      onOutput?.call(_emitter.bracketedPaste(text));
    } else {
      textInput(text);
    }
  }

  // Handle a mouse event and return true if it was handled.
  bool mouseInput(
    TerminalMouseButton button,
    TerminalMouseButtonState buttonState,
    CellOffset position, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
    bool motion = false,
    int? pixelX,
    int? pixelY,
  }) {
    final output = mouseHandler?.call(TerminalMouseEvent(
      button: button,
      buttonState: buttonState,
      position: position,
      pixelX: pixelX,
      pixelY: pixelY,
      state: this,
      platform: platform,
      shift: shift,
      alt: alt,
      ctrl: ctrl,
      motion: motion,
    ));
    if (output != null) {
      onOutput?.call(output);
      return true;
    }
    return false;
  }

  /// Resize the terminal screen. [newWidth] and [newHeight] should be greater
  /// than 0. Text reflow is currently not implemented and will be avaliable in
  /// the future.
  @override
  void resize(
    int newWidth,
    int newHeight, [
    int? pixelWidth,
    int? pixelHeight,
  ]) {
    newWidth = max(newWidth, 1);
    newHeight = max(newHeight, 1);

    onResize?.call(newWidth, newHeight, pixelWidth ?? 0, pixelHeight ?? 0);

    //we need to resize both buffers so that they are ready when we switch between them
    _altBuffer.resize(_viewWidth, _viewHeight, newWidth, newHeight);
    _mainBuffer.resize(_viewWidth, _viewHeight, newWidth, newHeight);

    _viewWidth = newWidth;
    _viewHeight = newHeight;

    if (buffer == _altBuffer) {
      buffer.clearScrollback();
    }

    _altBuffer.resetVerticalMargins();
    _mainBuffer.resetVerticalMargins();
  }

  @override
  String toString() {
    return 'Terminal(#$hashCode, $_viewWidth x $_viewHeight, ${_buffer.height} lines)';
  }

  /* Handlers */

  @override
  void writeChar(int char) {
    _precedingCodepoint = char;
    _buffer.writeChar(char);
  }

  /* SBC */

  @override
  void bell() {
    onBell?.call();
  }

  @override
  void backspaceReturn() {
    _buffer.moveCursorX(-1);
  }

  @override
  void tab() {
    final nextStop = _tabStops.find(_buffer.cursorX + 1, _viewWidth);

    if (nextStop != null) {
      _buffer.setCursorX(nextStop);
    } else {
      _buffer.setCursorX(_viewWidth);
      _buffer.cursorGoForward(); // Enter pending-wrap state
    }
  }

  @override
  void lineFeed() {
    _buffer.lineFeed();
  }

  @override
  void carriageReturn() {
    _buffer.setCursorX(0);
  }

  @override
  void shiftOut() {
    _buffer.charset.use(1);
  }

  @override
  void shiftIn() {
    _buffer.charset.use(0);
  }

  @override
  void unknownSBC(int char) {
    // no-op
  }

  /* ANSI sequence */

  @override
  void saveCursor() {
    _buffer.saveCursor();
  }

  @override
  void restoreCursor() {
    _buffer.restoreCursor();
  }

  @override
  void resetSavedCursor() {
    _buffer.resetSavedCursor();
  }

  @override
  void index() {
    _buffer.index();
  }

  @override
  void nextLine() {
    _buffer.index();
    _buffer.setCursorX(0);
  }

  @override
  void setTapStop() {
    _tabStops.isSetAt(_buffer.cursorX);
  }

  @override
  void reverseIndex() {
    _buffer.reverseIndex();
  }

  @override
  void designateCharset(int charset, int name) {
    _buffer.charset.designate(charset, name);
  }

  @override
  void unkownEscape(int char) {
    // no-op
  }

  /* CSI */

  @override
  void repeatPreviousCharacter(int count) {
    if (_precedingCodepoint == 0) {
      return;
    }

    for (var i = 0; i < count; i++) {
      _buffer.writeChar(_precedingCodepoint);
    }
  }

  @override
  void setCursor(int x, int y) {
    _buffer.setCursor(x, y);
  }

  @override
  void setCursorX(int x) {
    _buffer.setCursorX(x);
  }

  @override
  void setCursorY(int y) {
    _buffer.setCursorY(y);
  }

  @override
  void moveCursorX(int offset) {
    _buffer.moveCursorX(offset);
  }

  @override
  void moveCursorY(int n) {
    _buffer.moveCursorY(n);
  }

  @override
  void clearTabStopUnderCursor() {
    _tabStops.clearAt(_buffer.cursorX);
  }

  @override
  void clearAllTabStops() {
    _tabStops.clearAll();
  }

  @override
  void sendPrimaryDeviceAttributes() {
    onOutput?.call(_emitter.primaryDeviceAttributes());
  }

  @override
  void sendSecondaryDeviceAttributes() {
    onOutput?.call(_emitter.secondaryDeviceAttributes());
  }

  @override
  void sendTertiaryDeviceAttributes() {
    onOutput?.call(_emitter.tertiaryDeviceAttributes());
  }

  @override
  void sendKittyKeyboardState() {
    // Kitty keyboard flags are not enabled by SSTerm.
    onOutput?.call('\x1b[?0u');
  }

  @override
  void sendXtvVersion() {
    // XTVERSION uses DCS and identifies this terminal without claiming to be
    // iTerm2 or xterm itself.
    onOutput?.call('\x1bP>|${capabilities.termName}\x1b\\');
  }

  @override
  void requestTermcap(List<String> names) {
    // XTGETTCAP values are hexadecimal. `indn` is the terminal capability
    // Fish probes at startup: ESC[%p1%dS (scroll down N lines).
    const capabilities = <String, String>{
      '696e646e': '1b5b257031256453',
    };

    final response = <String>[];
    for (final name in names) {
      final value = capabilities[name.toLowerCase()];
      if (value == null) {
        onOutput?.call('\x1bP0+r\x1b\\');
        return;
      }
      response.add('${name.toLowerCase()}=$value');
    }

    onOutput?.call('\x1bP1+r${response.join(';')}\x1b\\');
  }

  @override
  void requestBackgroundColor({required bool useBellTerminator}) {
    onOutput?.call(
      '\x1b]11;${capabilities.backgroundColorReport}${_oscTerminator(useBellTerminator)}',
    );
  }

  @override
  void requestItermCapabilities({required bool useBellTerminator}) {
    onOutput?.call(
      '\x1b]1337;Capabilities=${TerminalCapabilities.featureReport}'
      '${_oscTerminator(useBellTerminator)}',
    );
  }

  static String _oscTerminator(bool useBellTerminator) {
    return useBellTerminator ? '\x07' : '\x1b\\';
  }

  @override
  void sendOperatingStatus() {
    onOutput?.call(_emitter.operatingStatus());
  }

  @override
  void sendCursorPosition() {
    onOutput?.call(_emitter.cursorPosition(_buffer.cursorX, _buffer.cursorY));
  }

  @override
  void setMargins(int top, [int? bottom]) {
    _buffer.setVerticalMargins(top, bottom ?? viewHeight - 1);
  }

  @override
  void cursorNextLine(int amount) {
    _buffer.moveCursorY(amount);
    _buffer.setCursorX(0);
  }

  @override
  void cursorPrecedingLine(int amount) {
    _buffer.moveCursorY(-amount);
    _buffer.setCursorX(0);
  }

  @override
  void eraseDisplayBelow() {
    _buffer.eraseDisplayFromCursor();
  }

  @override
  void eraseDisplayAbove() {
    _buffer.eraseDisplayToCursor();
  }

  @override
  void eraseDisplay() {
    _buffer.eraseDisplay();
  }

  @override
  void eraseScrollbackOnly() {
    _buffer.clearScrollback();
  }

  @override
  void eraseLineRight() {
    _buffer.eraseLineFromCursor();
  }

  @override
  void eraseLineLeft() {
    _buffer.eraseLineToCursor();
  }

  @override
  void eraseLine() {
    _buffer.eraseLine();
  }

  @override
  void insertLines(int amount) {
    _buffer.insertLines(amount);
  }

  @override
  void deleteLines(int amount) {
    _buffer.deleteLines(amount);
  }

  @override
  void deleteChars(int amount) {
    _buffer.deleteChars(amount);
  }

  @override
  void scrollUp(int amount) {
    _buffer.scrollUp(amount);
  }

  @override
  void scrollDown(int amount) {
    _buffer.scrollDown(amount);
  }

  @override
  void eraseChars(int amount) {
    _buffer.eraseChars(amount);
  }

  @override
  void insertBlankChars(int amount) {
    _buffer.insertBlankChars(amount);
  }

  @override
  void sendSize() {
    onOutput?.call(_emitter.size(viewHeight, viewWidth));
  }

  @override
  void unknownCSI(int finalByte) {
    // no-op
  }

  /* Modes */

  @override
  void setInsertMode(bool enabled) {
    _insertMode = enabled;
  }

  @override
  void setLineFeedMode(bool enabled) {
    _lineFeedMode = enabled;
  }

  @override
  void setUnknownMode(int mode, bool enabled) {
    // no-op
  }

  /* DEC Private modes */

  @override
  void setCursorKeysMode(bool enabled) {
    _cursorKeysMode = enabled;
  }

  @override
  void setReverseDisplayMode(bool enabled) {
    _reverseDisplayMode = enabled;
  }

  @override
  void setOriginMode(bool enabled) {
    _originMode = enabled;
  }

  @override
  void setColumnMode(bool enabled) {
    // no-op
  }

  @override
  void setAutoWrapMode(bool enabled) {
    _autoWrapMode = enabled;
  }

  @override
  void setMouseMode(MouseMode mode) {
    _mouseMode = mode;
  }

  @override
  void setCursorBlinkMode(bool enabled) {
    _cursorBlinkMode = enabled;
  }

  @override
  void setCursorVisibleMode(bool enabled) {
    _cursorVisibleMode = enabled;
  }

  @override
  void useAltBuffer() {
    _buffer = _altBuffer;
  }

  @override
  void useMainBuffer() {
    _buffer = _mainBuffer;
  }

  @override
  void clearAltBuffer() {
    _altBuffer.clear();
  }

  @override
  void setAppKeypadMode(bool enabled) {
    _appKeypadMode = enabled;
  }

  @override
  void setReportFocusMode(bool enabled) {
    _reportFocusMode = enabled;
  }

  @override
  void setCursorShape(int ps) {
    if (_decscusrShape == ps) return;
    _decscusrShape = ps;
    // notifyListeners() is called at the end of write(); no explicit call needed
    // here since this is only invoked from the parser during write().
  }

  @override
  void setMouseReportMode(MouseReportMode mode) {
    _mouseReportMode = mode;
  }

  @override
  void setAltBufferMouseScrollMode(bool enabled) {
    _altBufferMouseScrollMode = enabled;
  }

  @override
  void setBracketedPasteMode(bool enabled) {
    _bracketedPasteMode = enabled;
  }

  @override
  void setUnknownDecMode(int mode, bool enabled) {
    // no-op
  }

  /* Select Graphic Rendition (SGR) */

  @override
  void resetCursorStyle() {
    _cursorStyle.reset();
  }

  @override
  void setCursorBold() {
    _cursorStyle.setBold();
  }

  @override
  void setCursorFaint() {
    _cursorStyle.setFaint();
  }

  @override
  void setCursorItalic() {
    _cursorStyle.setItalic();
  }

  @override
  void setCursorUnderline() {
    _cursorStyle.setUnderline();
  }

  @override
  void setCursorUnderlineStyle(int style) {
    _cursorStyle.setUnderlineStyle(style);
  }

  @override
  void setCursorBlink() {
    _cursorStyle.setBlink();
  }

  @override
  void setCursorInverse() {
    _cursorStyle.setInverse();
  }

  @override
  void setCursorInvisible() {
    _cursorStyle.setInvisible();
  }

  @override
  void setCursorStrikethrough() {
    _cursorStyle.setStrikethrough();
  }

  @override
  void unsetCursorBold() {
    _cursorStyle.unsetBold();
  }

  @override
  void unsetCursorFaint() {
    _cursorStyle.unsetFaint();
  }

  @override
  void unsetCursorItalic() {
    _cursorStyle.unsetItalic();
  }

  @override
  void unsetCursorUnderline() {
    _cursorStyle.unsetUnderline();
  }

  @override
  void unsetCursorBlink() {
    _cursorStyle.unsetBlink();
  }

  @override
  void unsetCursorInverse() {
    _cursorStyle.unsetInverse();
  }

  @override
  void unsetCursorInvisible() {
    _cursorStyle.unsetInvisible();
  }

  @override
  void unsetCursorStrikethrough() {
    _cursorStyle.unsetStrikethrough();
  }

  @override
  void setForegroundColor16(int color) {
    _cursorStyle.setForegroundColor16(color);
  }

  @override
  void setForegroundColor256(int index) {
    _cursorStyle.setForegroundColor256(index);
  }

  @override
  void setForegroundColorRgb(int r, int g, int b) {
    _cursorStyle.setForegroundColorRgb(r, g, b);
  }

  @override
  void resetForeground() {
    _cursorStyle.resetForegroundColor();
  }

  @override
  void setBackgroundColor16(int color) {
    _cursorStyle.setBackgroundColor16(color);
  }

  @override
  void setBackgroundColor256(int index) {
    _cursorStyle.setBackgroundColor256(index);
  }

  @override
  void setBackgroundColorRgb(int r, int g, int b) {
    _cursorStyle.setBackgroundColorRgb(r, g, b);
  }

  @override
  void resetBackground() {
    _cursorStyle.resetBackgroundColor();
  }

  @override
  void unsupportedStyle(int param) {
    // no-op
  }

  /* OSC */

  @override
  void setTitle(String name) {
    onTitleChange?.call(name);
  }

  @override
  void setIconName(String name) {
    onIconChange?.call(name);
  }

  @override
  void unknownOSC(String ps, List<String> pt) {
    onPrivateOSC?.call(ps, pt);
  }

  @override
  void setCursorOverline() {
    _cursorStyle.setOverline();
  }

  @override
  void unsetCursorOverline() {
    _cursorStyle.unsetOverline();
  }

  @override
  void setUnderlineColor256(int index) {
    _cursorStyle.setUnderlineColor256(index);
  }

  @override
  void setUnderlineColorRgb(int r, int g, int b) {
    _cursorStyle.setUnderlineColorRgb(r, g, b);
  }

  @override
  void resetUnderlineColor() {
    _cursorStyle.resetUnderlineColor();
  }

  @override
  void setWorkingDirectory(String uri) {
    onWorkingDirectoryChange?.call(uri);
  }

  @override
  void setClipboard(String data) {
    try {
      final decoded = utf8.decode(base64.decode(data));
      onClipboardWrite?.call(decoded);
    } catch (_) {
      onClipboardWrite?.call(data);
    }
  }

  @override
  void requestClipboard() {
    onClipboardRead?.call();
  }
}
