import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/rust_terminal_bridge.dart';
import 'package:ssterm/services/rust_terminal_core.dart';
import 'package:xterm/xterm.dart';

String _libraryPath() {
  const base = 'native/terminal_core/target/release';
  if (Platform.isMacOS) return '$base/libssterm_terminal_core.dylib';
  if (Platform.isWindows) return '$base/ssterm_terminal_core.dll';
  return '$base/libssterm_terminal_core.so';
}

void main() {
  final path = _libraryPath();
  final available = File(path).existsSync();

  test(
    'soft-wrapped rows copy without newlines, hard breaks keep them',
    () {
      final terminal = Terminal()..resize(10, 4);
      final core = RustTerminalCore.open(
        columns: 10,
        rows: 4,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      try {
        bridge.write(utf8.encode('abcdefghijklmnopqrstuvwxy\r\nshort'));
        final buffer = terminal.buffer;
        final text = buffer.getText(
          BufferRangeLine(
            CellOffset(0, buffer.scrollBack),
            CellOffset(9, buffer.scrollBack + 3),
          ),
        );
        expect(text.split('\n').first, 'abcdefghijklmnopqrstuvwxy');
        expect(text, contains('\nshort'));
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'rows wrapped before a wide character copy without newlines',
    () {
      final terminal = Terminal()..resize(5, 3);
      final core = RustTerminalCore.open(
        columns: 5,
        rows: 3,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      try {
        bridge.write(utf8.encode('中文中文'));
        final buffer = terminal.buffer;
        final text = buffer.getText(
          BufferRangeLine(
            CellOffset(0, buffer.scrollBack),
            CellOffset(5, buffer.scrollBack + 1),
          ),
        );
        expect(text, '中文中文');
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge matches full rebuild for every split of a synchronized redraw',
    () {
      final bytes = utf8.encode(
        'old top\r\nold bottom'
        '\x1b[?2026h\x1b[H\x1b[2J'
        '\x1b[31m中😀\x1b[0m\x1b[2;1Hfresh'
        '\x1b[?2026l',
      );
      for (var split = 0; split <= bytes.length; split++) {
        final terminal = Terminal()..resize(12, 4);
        final core = RustTerminalCore.open(
          columns: 12,
          rows: 4,
          libraryPath: path,
        );
        final bridge = RustTerminalBridge(core: core, terminal: terminal);
        final rebuilt = RustTerminalRenderBuffer();
        try {
          bridge.write(bytes.sublist(0, split));
          bridge.write(bytes.sublist(split));
          core.renderSnapshotInto(rebuilt, incremental: false);
          for (var row = 0; row < 4; row++) {
            final line =
                terminal.buffer.lines[terminal.buffer.scrollBack + row];
            expect(
              line.data.take(12 * 5),
              orderedEquals(rebuilt.rowWords(row)),
              reason: 'split $split, row $row',
            );
          }
        } finally {
          rebuilt.close();
          bridge.close();
          core.close();
        }
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge applies live width settings to the native parser',
    () {
      final terminal = Terminal()..resize(10, 1);
      final core = RustTerminalCore.open(
        columns: 10,
        rows: 1,
        maxScrollbackRows: 0,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });

      bridge.write(utf8.encode('※'));
      expect(core.cell(0, 0).width, 1);

      terminal.widthPolicy.ambiguousDoubleWidth = true;
      bridge.write(utf8.encode('\r※'));
      expect(core.cell(0, 0).width, 2);
      expect(terminal.buffer.lines[0].getWidth(0), 2);

      terminal.widthPolicy.profile = WidthProfile.legacy;
      bridge.write(utf8.encode('\r✔X'));
      expect(core.cell(0, 0).width, 1);
      expect(core.cell(0, 1).codepoint, 'X'.codeUnitAt(0));
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge makes Rust screen, history, modes, and replies authoritative',
    () {
      final mouseReports = <String>[];
      final terminal = Terminal(onOutput: mouseReports.add)..resize(4, 2);
      final core = RustTerminalCore.open(
        columns: 4,
        rows: 2,
        libraryPath: path,
      );
      final replies = <int>[];
      final workingDirectories = <String>[];
      final bridge = RustTerminalBridge(
        core: core,
        terminal: terminal,
        onResponseBytes: replies.addAll,
        onWorkingDirectoryChange: workingDirectories.add,
      );
      addTearDown(() {
        bridge.close();
        core.close();
      });

      bridge.write(
        utf8.encode(
          'aa\r\nbb\r\ncc\r\ndd'
          '\x1b]7;file:///tmp\x07'
          '\x1b[?1h\x1b[?25l\x1b[?1006;1000h\x1b[?2004h\x1b[0c',
        ),
      );

      expect(terminal.mainBuffer.scrollBack, 2);
      expect(terminal.mainBuffer.lines[0].toString(), 'aa');
      expect(terminal.mainBuffer.lines[1].toString(), 'bb');
      expect(terminal.mainBuffer.lines[2].toString(), 'cc');
      expect(terminal.mainBuffer.lines[3].toString(), 'dd');
      expect(terminal.cursorKeysMode, isTrue);
      expect(terminal.cursorVisibleMode, isFalse);
      expect(terminal.bracketedPasteMode, isTrue);
      expect(terminal.mouseMode, MouseMode.upDownScroll);
      expect(terminal.mouseReportMode, MouseReportMode.sgr);
      terminal.mouseInput(
        TerminalMouseButton.left,
        TerminalMouseButtonState.down,
        const CellOffset(1, 1),
      );
      terminal.mouseInput(
        TerminalMouseButton.left,
        TerminalMouseButtonState.up,
        const CellOffset(1, 1),
      );
      expect(mouseReports, ['\x1b[<0;2;2M', '\x1b[<0;2;2m']);
      // Conservative DA1 answer shared with the Dart terminal and the
      // pty_core ConPTY sidecar handshake reply.
      expect(utf8.decode(replies), '\x1b[?1;2c');
      expect(workingDirectories, ['/tmp']);
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge reconciles layout races before importing native rows',
    () {
      final terminal = Terminal()..resize(4, 2);
      final core = RustTerminalCore.open(
        columns: 4,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });

      // Simulates Flutter layout changing after the PTY/core was created but
      // before that pane's onResize callback was installed.
      terminal.resize(7, 3);
      expect(() => bridge.write(utf8.encode('ready')), returnsNormally);
      expect(
        terminal.buffer.lines[terminal.buffer.lines.length - 1].toString(),
        isNot(contains('ready')),
      );
      expect(terminal.buffer.lines[0].toString(), contains('ready'));
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge reconciles a core opened with dimensions captured before a resize',
    () {
      // Reproduces the rare first-launch blank local tab: the deferred PTY
      // spawn captured its size from the onResize that started it, the pane
      // then resized while the spawn awaited login-PATH resolution, and the
      // native core was still opened with the stale captured size.
      final terminal = Terminal()..resize(4, 2);
      terminal.resize(7, 3);
      final core = RustTerminalCore.open(
        columns: 4,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });

      expect(() => bridge.write(utf8.encode('ready')), returnsNormally);
      expect(terminal.buffer.lines[0].toString(), contains('ready'));
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge retains Codex history inserted through a partial scroll region',
    () {
      final terminal = Terminal()..resize(8, 5);
      final core = RustTerminalCore.open(
        columns: 8,
        rows: 5,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });

      bridge.write(
        utf8.encode(
          'old-one\r\nold-two'
          '\x1b[1;3r\x1b[3;1H'
          '\r\nnew-one\r\nnew-two'
          '\x1b[r',
        ),
      );

      expect(terminal.mainBuffer.scrollBack, 2);
      expect(terminal.mainBuffer.lines[0].toString(), 'old-one');
      expect(terminal.mainBuffer.lines[1].toString(), 'old-two');
      expect(terminal.mainBuffer.lines[3].toString(), 'new-one');
      expect(terminal.mainBuffer.lines[4].toString(), 'new-two');
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge publishes synchronized output as one complete frame',
    () {
      final terminal = Terminal()..resize(4, 2);
      final core = RustTerminalCore.open(
        columns: 4,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });

      bridge.write(utf8.encode('\x1b[?2026hA'));
      expect(terminal.buffer.lines[0].toString(), isEmpty);

      bridge.write(utf8.encode('\x1b[?2026l'));
      expect(terminal.buffer.lines[0].toString(), 'A');
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge clears an earlier TUI frame when its redraw spans PTY chunks',
    () {
      final terminal = Terminal()..resize(12, 2);
      final core = RustTerminalCore.open(
        columns: 12,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });

      bridge.write(utf8.encode('stale-top\r\nstale-bottom'));
      // A real TUI can send its cursor motion, erase, and replacement text in
      // different PTY reads. The Flutter model must mirror the final native
      // frame rather than retain cells from the old one between those writes.
      bridge.write(utf8.encode('\x1b[1;1H\x1b[2K'));
      bridge.write(utf8.encode('fresh-top'));
      bridge.write(utf8.encode('\x1b[2;1H\x1b[2Kfresh-bottom'));

      expect(terminal.buffer.lines[0].toString(), 'fresh-top');
      expect(terminal.buffer.lines[1].toString(), 'fresh-bottom');
      expect(terminal.buffer.lines[0].toString(), isNot(contains('stale')));
      expect(terminal.buffer.lines[1].toString(), isNot(contains('stale')));
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  testWidgets('bridge defers a resize publish until after terminal layout', (
    tester,
  ) async {
    final terminal = Terminal();
    final core = RustTerminalCore.open(
      columns: terminal.viewWidth,
      rows: terminal.viewHeight,
      libraryPath: path,
    );
    final bridge = RustTerminalBridge(core: core, terminal: terminal);
    addTearDown(() {
      bridge.close();
      core.close();
    });
    terminal.onResize = (columns, rows, _, _) => bridge.resize(columns, rows);

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(width: 480, height: 320, child: TerminalView(terminal)),
      ),
    );
    expect(tester.takeException(), isNull);

    await tester.pump();
    expect(tester.takeException(), isNull);
  }, skip: !available);

  testWidgets('bridge preserves text through a split-width round trip', (
    tester,
  ) async {
    final terminal = Terminal()..resize(8, 2);
    final core = RustTerminalCore.open(columns: 8, rows: 2, libraryPath: path);
    final bridge = RustTerminalBridge(core: core, terminal: terminal);
    addTearDown(() {
      bridge.close();
      core.close();
    });
    terminal.onResize = (columns, rows, _, _) => bridge.resize(columns, rows);

    bridge.write(utf8.encode('abcdefgh'));
    terminal.resize(4, 2);
    await tester.pump();
    expect(terminal.buffer.lines[0].toString(), 'abcd');
    expect(terminal.buffer.lines[1].toString(), 'efgh');

    terminal.resize(8, 2);
    await tester.pump();
    expect(terminal.buffer.lines[0].toString(), 'abcdefgh');
    expect(terminal.buffer.lines[1].toString(), '');
  }, skip: !available);

  testWidgets('bridge does not add blank lines for a bottom-dock resize', (
    tester,
  ) async {
    final terminal = Terminal()..resize(4, 4);
    final core = RustTerminalCore.open(columns: 4, rows: 4, libraryPath: path);
    final bridge = RustTerminalBridge(core: core, terminal: terminal);
    addTearDown(() {
      bridge.close();
      core.close();
    });
    terminal.onResize = (columns, rows, _, _) => bridge.resize(columns, rows);

    bridge.write(utf8.encode('top'));
    terminal.resize(4, 2);
    await tester.pump();
    expect(terminal.buffer.lines[0].toString(), 'top');
    expect(terminal.buffer.lines[1].toString(), '');

    terminal.resize(4, 4);
    await tester.pump();
    expect(terminal.buffer.lines[0].toString(), 'top');
  }, skip: !available);
}
