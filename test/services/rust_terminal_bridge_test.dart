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
    'bridge imports OSC 8 hyperlinks and cell ids',
    () {
      final terminal = Terminal()..resize(20, 2);
      final core = RustTerminalCore.open(
        columns: 20,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      try {
        bridge.write(utf8.encode(
          '\x1b]8;;https://example.com/x\x1b\\link\x1b]8;;\x1b\\ plain',
        ));
        expect(terminal.hyperlinks[1], 'https://example.com/x');
        final line = terminal.buffer.lines[0];
        expect((line.getAttributes(0) >> 12) & 0xfff, 1);
        expect((line.getAttributes(3) >> 12) & 0xfff, 1);
        expect((line.getAttributes(5) >> 12) & 0xfff, 0);
        // Link underline is controlled by TerminalLinkMode in the renderer,
        // not hard-coded into the cell attributes.
        expect(line.getAttributes(0) & CellAttr.underline, 0);

        // RIS + new link with the same count must replace the cached URI.
        bridge.write(utf8.encode(
          '\x1bc\x1b]8;;https://example.com/y\x1b\\next\x1b]8;;\x1b\\',
        ));
        expect(terminal.hyperlinks[1], 'https://example.com/y');
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge forwards OSC 9 and 777 desktop notifications',
    () {
      final terminal = Terminal()..resize(20, 2);
      final core = RustTerminalCore.open(
        columns: 20,
        rows: 2,
        libraryPath: path,
      );
      final received = <(String, String)>[];
      final bridge = RustTerminalBridge(
        core: core,
        terminal: terminal,
        onNotification: (title, body) => received.add((title, body)),
      );
      try {
        bridge.write(utf8.encode('\x1b]9;4;1;50\x07'));
        expect(received, isEmpty);

        bridge.write(utf8.encode('\x1b]9;Build finished\x07'));
        bridge.write(utf8.encode('\x1b]777;notify;Cargo;All green\x1b\\'));
        expect(received, [
          ('', 'Build finished'),
          ('Cargo', 'All green'),
        ]);
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge imports OSC 133/633 shell command blocks and CWD',
    () {
      final terminal = Terminal()..resize(20, 5);
      final core = RustTerminalCore.open(
        columns: 20,
        rows: 5,
        libraryPath: path,
      );
      final cwds = <String>[];
      final bridge = RustTerminalBridge(
        core: core,
        terminal: terminal,
        onWorkingDirectoryChange: cwds.add,
      );
      try {
        bridge.write(utf8.encode(
          '\x1b]133;A\x07\$ \x1b]133;B\x07echo hi\r\n'
          '\x1b]133;C\x07hi\r\n'
          '\x1b]133;D;0\x07\x1b]633;P;Cwd=/tmp/demo\x07'
          '\x1b]633;A\x07\$ \x1b]633;B\x07false\r\n'
          '\x1b]633;C\x07err\r\n\x1b]633;D;1\x07',
        ));
        expect(cwds, ['/tmp/demo']);
        expect(terminal.shellCommandBlocks, hasLength(2));
        expect(terminal.shellCommandBlocks[0].exitCode, 0);
        expect(terminal.shellCommandBlocks[1].exitCode, 1);
        expect(
          terminal.commandBlockOutput(terminal.shellCommandBlocks[0]),
          'hi',
        );
        expect(terminal.previousPromptRow(3), 2);
        expect(terminal.nextPromptRow(0), 2);
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge imports combining marks and ZWJ grapheme clusters for text copy',
    () {
      final terminal = Terminal()..resize(20, 2);
      final core = RustTerminalCore.open(
        columns: 20,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      try {
        bridge.write(utf8.encode('cafe\u0301 👩\u200d💻 ok'));
        expect(terminal.graphemes.values, contains('e\u0301'));
        expect(terminal.graphemes.values, contains('👩\u200d💻'));
        expect(terminal.buffer.getText().trimRight(), 'cafe\u0301 👩\u200d💻 ok');
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge imports keyboard protocol state',
    () {
      final terminal = Terminal()..resize(20, 2);
      final core = RustTerminalCore.open(
        columns: 20,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      try {
        bridge.write(utf8.encode('\x1b[>4;1m\x1b[>1u\x1b[?1016h'));
        expect(terminal.modifyOtherKeys, 1);
        expect(terminal.kittyKeyboardFlags, 1);
        expect(terminal.mousePixelMode, isTrue);
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'bridge imports OSC color overrides',
    () {
      final terminal = Terminal()..resize(20, 2);
      final core = RustTerminalCore.open(
        columns: 20,
        rows: 2,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(core: core, terminal: terminal);
      try {
        bridge.write(utf8.encode(
          '\x1b]10;#112233\x1b\\\x1b]4;2;rgb:11/22/33\x1b\\',
        ));
        expect(terminal.foregroundOverride, 0x112233);
        expect(terminal.paletteOverrides[2], 0x112233);
      } finally {
        bridge.close();
        core.close();
      }
    },
    skip: available ? false : 'run cargo build --release before this ABI test',
  );

  test(
    'programs write the clipboard through OSC 52 but cannot read it',
    () {
      final written = <String>[];
      final responses = <int>[];
      var reads = 0;
      final terminal = Terminal()
        ..resize(10, 4)
        ..onClipboardWrite = written.add
        ..onClipboardRead = () => reads++;
      final core = RustTerminalCore.open(
        columns: 10,
        rows: 4,
        libraryPath: path,
      );
      final bridge = RustTerminalBridge(
        core: core,
        terminal: terminal,
        onResponseBytes: responses.addAll,
      );
      try {
        final copied = '中文 copied\n' * 200;
        final sequence = utf8.encode(
          '\x1b]52;c;${base64.encode(utf8.encode(copied))}\x07',
        );
        bridge.write(sequence.sublist(0, 20));
        expect(written, isEmpty);
        bridge.write(sequence.sublist(20));
        expect(written, [copied]);

        bridge.write(utf8.encode('\x1b]52;c;not base64!\x07'));
        bridge.write(utf8.encode('\x1b]52;c;/w==\x07'));
        bridge.write(utf8.encode('\x1b]52;c;?\x07text'));
        expect(written, [copied]);
        expect(reads, 0);
        expect(responses, isEmpty);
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

  group('selection while native output scrolls', () {
    late Terminal terminal;
    late RustTerminalCore core;
    late RustTerminalBridge bridge;

    void open({int maxLines = 1000}) {
      terminal = Terminal(maxLines: maxLines)..resize(12, 4);
      core = RustTerminalCore.open(columns: 12, rows: 4, libraryPath: path);
      bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });
    }

    void write(String text) => bridge.write(utf8.encode(text));

    /// Selects the first [length] cells of a screen row, the way the view
    /// does, and returns a reader for the text the selection now covers.
    String Function() select(int row, int length) {
      final buffer = terminal.buffer;
      final y = buffer.scrollBack + row;
      final begin = buffer.createAnchorFromOffset(CellOffset(0, y));
      final end = buffer.createAnchorFromOffset(CellOffset(length, y));
      return () => begin.attached && end.attached
          ? buffer.getText(BufferRangeLine(begin.offset, end.offset))
          : '<detached>';
    }

    test('follows its text into history', () {
      open();
      write('one\r\ntwo\r\nthree\r\nfour');
      final selected = select(1, 3);

      write('\r\nfive');
      expect(selected(), 'two');
      write('\r\nsix\r\nseven\r\neight\r\nnine\r\nten\r\neleven');
      expect(selected(), 'two');
    }, skip: !available);

    test('follows its text while full history drops old rows', () {
      open(maxLines: 30);
      for (var i = 0; i < 50; i++) {
        write('row$i\r\n');
      }
      expect(terminal.buffer.height, 30);
      final selected = select(2, 5);
      expect(selected(), 'row49');

      write('a\r\nb\r\nc');
      expect(selected(), 'row49');
      write('\r\nd' * 30);
      expect(selected(), '<detached>');
    }, skip: !available);

    test('stays with rows pinned below a scroll region', () {
      open();
      write('one\r\ntwo\r\nthree\x1b[4;1Hfooter\x1b[1;3r\x1b[3;1H');
      final scrolling = select(1, 3);
      final pinned = select(3, 6);

      write('\r\nfour\r\nfive');
      expect(scrolling(), 'two');
      expect(pinned(), 'footer');
      expect(
        terminal.buffer.lines[terminal.buffer.height - 1].toString(),
        'footer',
      );
    }, skip: !available);

    test('follows its text through a burst of output', () async {
      open();
      write('one\r\ntwo\r\nthree\r\nfour');
      final selected = select(1, 3);

      write('\r\nx' * 400);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(terminal.buffer.scrollBack, 400);
      expect(selected(), 'two');
    }, skip: !available);
  });

  group('selection in a terminal view over native output', () {
    late Terminal terminal;
    late TerminalController controller;
    late RustTerminalBridge bridge;

    Future<void> open(WidgetTester tester) async {
      terminal = Terminal()..resize(12, 4);
      controller = TerminalController();
      final core = RustTerminalCore.open(
        columns: 12,
        rows: 4,
        libraryPath: path,
      );
      bridge = RustTerminalBridge(core: core, terminal: terminal);
      addTearDown(() {
        bridge.close();
        core.close();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: TerminalView(
            terminal,
            controller: controller,
            autoResize: false,
          ),
        ),
      );
    }

    Future<void> write(WidgetTester tester, String text) async {
      bridge.write(utf8.encode(text));
      await tester.pump();
    }

    /// Selects the first [length] cells of the screen row [row].
    Future<void> select(WidgetTester tester, int row, int length) async {
      final buffer = terminal.buffer;
      final y = buffer.scrollBack + row;
      controller.setSelection(
        buffer.createAnchorFromOffset(CellOffset(0, y)),
        buffer.createAnchorFromOffset(CellOffset(length, y)),
      );
      await tester.pump();
    }

    String? selected() {
      final selection = controller.selection;
      return selection == null ? null : terminal.buffer.getText(selection);
    }

    const fullScreen = '\x1b[?1049h\x1b[Hone\r\ntwo\r\nthree\r\nstatus';

    for (final entry in {
      'scrolls': '\x1b[S',
      'scrolls part of the screen': '\x1b[1;3r\x1b[3;1H\nfour',
      'redraws other text': '\x1b[H\x1b[2Jtwo\r\nthree\r\nfour',
      'erases the text': '\x1b[2;1H\x1b[K',
      'exits': '\x1b[?1049l',
    }.entries) {
      testWidgets('is cleared when a full-screen program ${entry.key}', (
        tester,
      ) async {
        await open(tester);
        await write(tester, fullScreen);
        await select(tester, 1, 3);
        expect(selected(), 'two');

        await write(tester, entry.value);
        expect(controller.selection, isNull);
      }, skip: !available);
    }

    testWidgets('is cleared when a full-screen program starts', (tester) async {
      await open(tester);
      await write(tester, 'one\r\ntwo');
      await select(tester, 1, 3);

      await write(tester, fullScreen);
      expect(controller.selection, isNull);
    }, skip: !available);

    testWidgets('survives changes around and styling of its text', (
      tester,
    ) async {
      await open(tester);
      await write(tester, fullScreen);
      await select(tester, 1, 3);

      await write(tester, '\x1b[4;1Hclock\x1b[2;8Hside');
      await write(tester, '\x1b[2;1H\x1b[7mtwo\x1b[0m');
      expect(selected(), 'two');
    }, skip: !available);

    testWidgets('is cleared when main screen text is rewritten', (
      tester,
    ) async {
      await open(tester);
      await write(tester, 'one\r\ntwo\r\nthree');
      await select(tester, 1, 3);

      await write(tester, '\x1b[2;1HTWO');
      expect(controller.selection, isNull);
    }, skip: !available);

    testWidgets('survives scrolling into history', (tester) async {
      await open(tester);
      await write(tester, 'one\r\ntwo\r\nthree\r\nfour');
      await select(tester, 1, 3);

      await write(tester, '\r\nfive\r\nsix\r\nseven');
      expect(selected(), 'two');
    }, skip: !available);

    testWidgets('survives a burst of output', (tester) async {
      await open(tester);
      await write(tester, 'one\r\ntwo\r\nthree\r\nfour');
      await select(tester, 1, 3);

      await write(tester, '\r\nx' * 400);
      await tester.pump(const Duration(milliseconds: 200));
      expect(terminal.buffer.scrollBack, 400);
      expect(selected(), 'two');
    }, skip: !available);
  });
}
