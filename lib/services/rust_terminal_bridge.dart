import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:xterm/xterm.dart';

import '../io/output_pipe.dart';
import 'remote_cwd_parser.dart';
import 'rust_terminal_core.dart';
import 'terminal_notification_service.dart';

/// Makes the Rust parser/screen model authoritative while retaining xterm's
/// mature Flutter input, selection, and painting surfaces.
///
/// Incoming bytes are parsed exactly once by Rust. A packed snapshot is then
/// copied into the existing painter model in row-sized typed-data operations;
/// no Dart escape parsing or per-cell FFI calls occur on this path.
class RustTerminalBridge implements TerminalByteSink {
  RustTerminalBridge({
    required this.core,
    required this.terminal,
    this.onResponseBytes,
    this.onWorkingDirectoryChange,
    this.onNotification,
  }) : _renderBuffer = RustTerminalRenderBuffer(
         initialWordCapacity:
             terminal.viewWidth *
             terminal.viewHeight *
             RustTerminalRenderBuffer.wordsPerCell,
       ),
       _historyBuffer = RustTerminalRenderBuffer(),
       // Deliberately impossible dimensions. The core is opened in the same
       // sync section as this constructor but only after async spawn gaps,
       // so its size may not match the terminal's yet; claiming the
       // terminal's size here would make every later reconcile skip itself
       // and every packed import throw. Starting mismatched forces the
       // first write()/resize() to align the core before importing rows.
       _columns = 0,
       _rows = 0;

  final RustTerminalCore core;
  final Terminal terminal;
  final void Function(Uint8List bytes)? onResponseBytes;
  final void Function(String path)? onWorkingDirectoryChange;
  final void Function(String title, String body)? onNotification;
  final RustTerminalRenderBuffer _renderBuffer;
  final RustTerminalRenderBuffer _historyBuffer;
  var _closed = false;
  int _columns;
  int _rows;
  int? _historyEpoch;
  var _scrollbackSequence = 0;
  var _hyperlinkCount = 0;
  var _hyperlinkEpoch = 0;
  var _graphemeCount = 0;
  var _graphemeEpoch = 0;
  var _colorEpoch = 0;
  var _shellMarksEpoch = 0;
  Timer? _historyRebuildTimer;
  Timer? _synchronizedOutputFlushTimer;
  var _resizePublishScheduled = false;

  static const _maxImmediateHistoryRows = 256;
  static const _historyRebuildDelay = Duration(milliseconds: 80);

  static const _modeInsert = 1 << 0;
  static const _modeLineFeed = 1 << 1;
  static const _modeCursorKeys = 1 << 2;
  static const _modeReverseDisplay = 1 << 3;
  static const _modeOrigin = 1 << 4;
  static const _modeAutoWrap = 1 << 5;
  static const _modeCursorBlink = 1 << 6;
  static const _modeCursorVisible = 1 << 7;
  static const _modeAppKeypad = 1 << 8;
  static const _modeReportFocus = 1 << 9;
  static const _modeAltMouseScroll = 1 << 10;
  static const _modeBracketedPaste = 1 << 11;
  static const _modeSynchronizedOutput = 1 << 12;

  @override
  void write(List<int> bytes) {
    if (_closed || bytes.isEmpty) return;
    core.setWidthPolicy(
      legacy: terminal.widthPolicy.profile == WidthProfile.legacy,
      ambiguousDoubleWidth: terminal.widthPolicy.ambiguousDoubleWidth,
    );
    _resizeCoreToTerminalIfNeeded();
    final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final update = core.feed(input);
    final response = core.takeResponse();
    if (response.isNotEmpty) onResponseBytes?.call(response);
    _forwardClipboardWrite();
    _forwardNotification();
    if (update.bellCount != 0) {
      for (var index = 0; index < update.bellCount; index++) {
        terminal.onBell?.call();
      }
    }
    if (update.titleChanged) terminal.onTitleChange?.call(core.title);
    if (update.workingDirectoryChanged) {
      final raw = core.workingDirectory;
      final path =
          RemoteCwdParser.pathFromFileUri(raw) ??
          (raw.startsWith('/') ||
                  (raw.length >= 3 && raw[1] == ':' && (raw[2] == r'\' || raw[2] == '/'))
              ? raw
              : null);
      if (path != null) onWorkingDirectoryChange?.call(path);
    }
    _publish(update);
  }

  void _forwardClipboardWrite() {
    final payload = core.takeClipboard();
    if (payload.isEmpty) return;
    final String text;
    try {
      text = utf8.decode(
        base64.decode(base64.normalize(String.fromCharCodes(payload))),
      );
    } on FormatException {
      return;
    }
    terminal.onClipboardWrite?.call(text);
  }

  void _forwardNotification() {
    final notification = core.takeNotification();
    if (notification == null) return;
    final handler = onNotification;
    if (handler != null) {
      handler(notification.title, notification.body);
      return;
    }
    unawaited(
      TerminalNotificationService.instance.notify(
        title: notification.title,
        body: notification.body,
      ),
    );
  }

  void _publish(
    RustTerminalCoreUpdate? update, {
    bool forceHistoryRebuild = false,
    bool forceSynchronizedOutput = false,
  }) {
    _resizeCoreToTerminalIfNeeded();
    core.renderSnapshotInto(_renderBuffer);
    final synchronizedOutput =
        _renderBuffer.modeFlags & _modeSynchronizedOutput != 0;
    if (synchronizedOutput && !forceSynchronizedOutput) {
      _synchronizedOutputFlushTimer ??= Timer(
        const Duration(milliseconds: 120),
        () {
          _synchronizedOutputFlushTimer = null;
          if (!_closed) {
            _publish(update, forceSynchronizedOutput: true);
          }
        },
      );
      return;
    }
    _synchronizedOutputFlushTimer?.cancel();
    _synchronizedOutputFlushTimer = null;
    _syncHistory(forceRebuild: forceHistoryRebuild);
    _syncModes();
    _syncHyperlinks();
    _syncGraphemes();
    _syncColors();
    _syncShellMarks();

    // `renderSnapshotInto` retains a complete native screen, updating it by
    // per-consumer row revisions. Import that same complete frame here; the
    // Dart model compares rows before copying and keeps unchanged rows intact.
    //
    // Partial imports rely on one dirty-row interval from a single native
    // feed.  Full-screen TUIs (Claude included) often split one visual update
    // across several PTY chunks: a cursor move/erase may arrive in a different
    // chunk from the replacement text.  Importing only the final dirty range
    // then leaves obsolete cells in xterm's buffer, which looks like text
    // permanently stuck on screen.  The typed-data row copies are cheap next
    // to snapshot creation and make the Flutter buffer an exact screen mirror.
    final dirtyStart = 0;
    final dirtyEnd = _renderBuffer.rows - 1;
    terminal.applyPackedScreen(
      packedCells: _renderBuffer.words,
      columns: _renderBuffer.columns,
      rows: _renderBuffer.rows,
      cursorColumn: _renderBuffer.cursorColumn,
      cursorRow: _renderBuffer.cursorRow,
      usingAlternateScreen: _renderBuffer.usingAlternateScreen,
      dirtyRowStart: dirtyStart,
      dirtyRowEnd: dirtyEnd,
      // A large backlog of history is imported after a short delay.
      historyPending:
          !_renderBuffer.usingAlternateScreen && _historyRebuildTimer != null,
    );
  }

  bool _syncHistory({bool forceRebuild = false}) {
    if (_renderBuffer.usingAlternateScreen) return false;
    final epoch = _renderBuffer.historyEpoch;
    final sequence = _renderBuffer.scrollbackSequence;
    final retained = _renderBuffer.scrollbackRows;
    final delta = sequence - _scrollbackSequence;
    final replace = _historyEpoch != epoch || delta < 0 || delta > retained;
    final rows = replace ? retained : delta;
    if (!forceRebuild && rows > _maxImmediateHistoryRows) {
      _historyRebuildTimer?.cancel();
      _historyRebuildTimer = Timer(_historyRebuildDelay, () {
        _historyRebuildTimer = null;
        if (!_closed) _publish(null, forceHistoryRebuild: true);
      });
      return false;
    }
    if (rows > 0) {
      core.historySnapshotInto(
        _historyBuffer,
        startRow: replace ? 0 : retained - rows,
        rowCount: rows,
      );
      terminal.applyPackedHistory(
        packedRows: _historyBuffer.words,
        columns: _renderBuffer.columns,
        rowCount: rows,
        replace: replace,
      );
    } else if (replace) {
      terminal.applyPackedHistory(
        packedRows: Uint32List(0),
        columns: _renderBuffer.columns,
        rowCount: 0,
        replace: true,
      );
    }
    _historyEpoch = epoch;
    _scrollbackSequence = sequence;
    _historyRebuildTimer?.cancel();
    _historyRebuildTimer = null;
    return replace;
  }

  void _syncModes() {
    final flags = _renderBuffer.modeFlags;
    terminal.applyExternalModes(
      insertMode: flags & _modeInsert != 0,
      lineFeedMode: flags & _modeLineFeed != 0,
      cursorKeysMode: flags & _modeCursorKeys != 0,
      reverseDisplayMode: flags & _modeReverseDisplay != 0,
      originMode: flags & _modeOrigin != 0,
      autoWrapMode: flags & _modeAutoWrap != 0,
      mouseMode:
          MouseMode.values[_renderBuffer.mouseMode.clamp(
            0,
            MouseMode.values.length - 1,
          )],
      mouseReportMode:
          MouseReportMode.values[_renderBuffer.mouseReportMode.clamp(
            0,
            MouseReportMode.values.length - 1,
          )],
      cursorBlinkMode: flags & _modeCursorBlink != 0,
      cursorVisibleMode: flags & _modeCursorVisible != 0,
      appKeypadMode: flags & _modeAppKeypad != 0,
      reportFocusMode: flags & _modeReportFocus != 0,
      altBufferMouseScrollMode: flags & _modeAltMouseScroll != 0,
      bracketedPasteMode: flags & _modeBracketedPaste != 0,
      cursorShape: _renderBuffer.cursorShape,
    );
    terminal.setKittyKeyboardFlags(core.kittyKeyboardFlags);
    terminal.setModifyOtherKeys(core.modifyOtherKeys);
    terminal.setMousePixelMode(core.mousePixelMode);
  }

  void _syncHyperlinks() {
    final epoch = core.hyperlinkEpoch;
    final count = core.hyperlinkCount;
    if (epoch == _hyperlinkEpoch && count == _hyperlinkCount) return;
    if (epoch != _hyperlinkEpoch || count < _hyperlinkCount) {
      // RIS discards the native table; ids are assigned from one again.
      terminal.clearHyperlinks();
      _hyperlinkCount = 0;
      _hyperlinkEpoch = epoch;
    }
    for (var id = _hyperlinkCount + 1; id <= count; id++) {
      final uri = core.hyperlink(id);
      if (uri.isNotEmpty) terminal.setHyperlink(id, uri);
    }
    _hyperlinkCount = count;
  }

  void _syncGraphemes() {
    final epoch = core.graphemeEpoch;
    final count = core.graphemeCount;
    if (epoch == _graphemeEpoch && count == _graphemeCount) return;
    if (epoch != _graphemeEpoch || count < _graphemeCount) {
      terminal.clearGraphemes();
      _graphemeCount = 0;
      _graphemeEpoch = epoch;
    }
    for (var id = _graphemeCount + 1; id <= count; id++) {
      final cluster = core.grapheme(id);
      if (cluster.isNotEmpty) terminal.setGrapheme(id, cluster);
    }
    _graphemeCount = count;
  }

  void _syncColors() {
    final epoch = core.colorEpoch;
    if (epoch == _colorEpoch) return;
    _colorEpoch = epoch;
    final overrides = core.colorOverrides();
    if (overrides != null) terminal.setColorOverrides(overrides);
  }

  void _syncShellMarks() {
    final epoch = core.shellMarksEpoch;
    if (epoch == _shellMarksEpoch) return;
    _shellMarksEpoch = epoch;
    final marks = core.shellMarks();
    terminal.setShellCommandBlocks(
      marks
          .map(
            (m) => ShellCommandBlock(
              promptRow: m.promptRow,
              commandRow: m.commandRow,
              outputRow: m.outputRow,
              endRow: m.endRow,
              exitCode: m.exitCode,
            ),
          )
          .toList(growable: false),
    );
  }

  void resize(int columns, int rows) {
    if (_closed) return;
    if (columns < 1 || rows < 1) return;
    if (_columns == columns && _rows == rows) return;
    core.resize(columns, rows);
    _columns = columns;
    _rows = rows;
    // Terminal.resize is called from RenderTerminal.performLayout. Publishing
    // synchronously would notify that same render object and make it dirty
    // while it is still being laid out. Defer the packed-screen import to the
    // completed frame and coalesce rapid width/height changes.
    _scheduleResizePublish();
  }

  void _scheduleResizePublish() {
    if (_resizePublishScheduled) return;
    _resizePublishScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _resizePublishScheduled = false;
      if (!_closed) _publish(null);
    });
  }

  void _resizeCoreToTerminalIfNeeded() {
    final columns = terminal.viewWidth;
    final rows = terminal.viewHeight;
    if (columns < 1 || rows < 1 || (_columns == columns && _rows == rows)) {
      return;
    }
    core.resize(columns, rows);
    _columns = columns;
    _rows = rows;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _historyRebuildTimer?.cancel();
    _synchronizedOutputFlushTimer?.cancel();
    _renderBuffer.close();
    _historyBuffer.close();
  }
}
