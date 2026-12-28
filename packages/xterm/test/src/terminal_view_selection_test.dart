import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/ui/render.dart';
import 'package:xterm/xterm.dart';

const _darkBg = Color(0xFF121820);
const _darkFg = Color(0xFFE6ECF2);
const _legacySelection = Color(0xFF2288FF);

const _lightBg = Color(0xFFFAFBFD);
const _lightFg = Color(0xFF1A2028);

TerminalTheme _makeTheme({
  required Color background,
  required Color foreground,
  Color selection = _legacySelection,
}) {
  return TerminalTheme(
    cursor: foreground,
    selection: selection,
    foreground: foreground,
    background: background,
    black: const Color(0xFF000000),
    red: const Color(0xFFCC2222),
    green: const Color(0xFF22AA44),
    yellow: const Color(0xFFCCAA00),
    blue: const Color(0xFF2266CC),
    magenta: const Color(0xFFAA22AA),
    cyan: const Color(0xFF22AAAA),
    white: const Color(0xFFCCCCCC),
    brightBlack: const Color(0xFF666666),
    brightRed: const Color(0xFFFF4444),
    brightGreen: const Color(0xFF44DD66),
    brightYellow: const Color(0xFFFFDD44),
    brightBlue: const Color(0xFF4488FF),
    brightMagenta: const Color(0xFFFF44FF),
    brightCyan: const Color(0xFF44FFFF),
    brightWhite: const Color(0xFFFFFFFF),
    searchHitBackground: const Color(0xFFFFFF00),
    searchHitBackgroundCurrent: const Color(0xFFFF9900),
    searchHitForeground: const Color(0xFF000000),
  );
}

class _SelectionHarness {
  _SelectionHarness(this.tester);

  final WidgetTester tester;
  final terminal = Terminal(maxLines: 200);
  final controller = TerminalController();
  final scrollController = ScrollController();
  final focusNode = FocusNode();
  final boundaryKey = GlobalKey();

  Future<void> pump({
    required TerminalTheme theme,
    String output = '',
    TerminalLinkMode linkMode = TerminalLinkMode.disabled,
    bool autofocus = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 500,
            height: 200,
            child: RepaintBoundary(
              key: boundaryKey,
              child: TerminalView(
                terminal,
                controller: controller,
                scrollController: scrollController,
                focusNode: focusNode,
                theme: theme,
                autofocus: autofocus,
                cursorBlink: false,
                alwaysShowCursor: false,
                textStyle: const TerminalStyle(fontSize: 16, height: 2),
                linkMode: linkMode,
              ),
            ),
          ),
        ),
      ),
    );
    if (output.isNotEmpty) {
      terminal.write(output);
    }
    await tester.pump();
  }

  TerminalViewState get view => tester.state(find.byType(TerminalView));
  RenderTerminal get render => view.renderTerminal;

  /// Reads the RGBA pixel color at relative position `(rx, ry)` inside cell `(x, y)`.
  Future<Color> sampleCell(
    int x,
    int y, {
    double rx = 0.5,
    double ry = 0.5,
  }) async {
    final boundary = boundaryKey.currentContext!.findRenderObject()!
        as RenderRepaintBoundary;
    final topLeft = boundary.globalToLocal(
      render.localToGlobal(render.getOffset(CellOffset(x, y))),
    );
    final px = (topLeft.dx + render.cellSize.width * rx).floor();
    final py = (topLeft.dy + render.cellSize.height * ry).floor();
    late Color result;
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final offset = (py * image.width + px) * 4;
      final r = bytes.getUint8(offset);
      final g = bytes.getUint8(offset + 1);
      final b = bytes.getUint8(offset + 2);
      final a = bytes.getUint8(offset + 3);
      result = Color.fromARGB(a, r, g, b);
      image.dispose();
    });
    return result;
  }

  /// Checks the underline strip along the bottom of cell `(x, y)` against
  /// [cellBackground] and [expectedUnderline]. Because a 1px horizontal line
  /// centered on an integer pixel coordinate is antialiased across two rows,
  /// each pixel blends [cellBackground] toward [expectedUnderline].
  Future<bool> hasUnderlineBlendingToward(
    int x,
    int y, {
    required Color cellBackground,
    required Color expectedUnderline,
  }) async {
    final boundary = boundaryKey.currentContext!.findRenderObject()!
        as RenderRepaintBoundary;
    final bottomLeft = boundary.globalToLocal(
      render.localToGlobal(
        render.getOffset(CellOffset(x, y)) +
            Offset(0, render.cellSize.height - 1),
      ),
    );
    var matchedRow = false;
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final width = render.cellSize.width.floor();
      bool isBlendBetween(Color actual, Color a, Color b) {
        if (actual == a) return false;
        double channelT(double v, double c1, double c2) =>
            (c2 - c1).abs() < 1e-6 ? 0.5 : (v - c1) / (c2 - c1);

        final tr = channelT(actual.r, a.r, b.r);
        final tg = channelT(actual.g, a.g, b.g);
        final tb = channelT(actual.b, a.b, b.b);
        return tr > 0.05 &&
            tr <= 1.02 &&
            tg > 0.05 &&
            tg <= 1.02 &&
            tb > 0.05 &&
            tb <= 1.02 &&
            (tr - tg).abs() < 0.08 &&
            (tg - tb).abs() < 0.08;
      }

      for (var dy = -1; dy <= 0; dy++) {
        var run = 0;
        for (var dx = 0; dx < width; dx++) {
          final px = bottomLeft.dx.ceil() + dx;
          final py = bottomLeft.dy.floor() + dy;
          final offset = (py * image.width + px) * 4;
          final c = Color.fromARGB(
            bytes.getUint8(offset + 3),
            bytes.getUint8(offset),
            bytes.getUint8(offset + 1),
            bytes.getUint8(offset + 2),
          );
          if (isBlendBetween(c, cellBackground, expectedUnderline)) run++;
        }
        if (run == width) matchedRow = true;
      }
      image.dispose();
    });
    return matchedRow;
  }

  void dispose() {
    controller.dispose();
    scrollController.dispose();
    focusNode.dispose();
  }
}

void main() {
  testWidgets(
      'dark theme selection inverts foreground and background over styled cells',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _darkBg, foreground: _darkFg);

    // Col 0: default upper-half block ▀ (top = glyph, bottom = bg)
    // Col 1: ANSI red fg + green bg + faint + upper-half block ▀
    // Col 2: inverse + red fg + green bg + upper-half block ▀
    // Col 3: plain space
    // Col 4: unselected upper-half block ▀
    await harness.pump(
      theme: theme,
      output: '\u2580'
          '\x1b[2;31;42m\u2580'
          '\x1b[0;7;31;42m\u2580'
          '\x1b[0m '
          '\u2580\r\n',
    );

    final recordedBefore = harness.render.debugRecordedLineCount;

    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(0, 0),
      harness.terminal.buffer.createAnchor(4, 0),
    );
    await tester.pump();

    // Dragging/updating selection does not re-record cached line layers.
    expect(harness.render.debugRecordedLineCount, recordedBefore);

    // Col 0: default cell — glyph (top) is darkBg, fill (bottom) is darkFg.
    expect(await harness.sampleCell(0, 0, ry: 0.2), _darkBg);
    expect(await harness.sampleCell(0, 0, ry: 0.8), _darkFg);

    // Col 1: ANSI red fg + green bg + faint — selection overrides all of them
    // to opaque darkBg glyph on opaque darkFg fill.
    expect(await harness.sampleCell(1, 0, ry: 0.2), _darkBg);
    expect(await harness.sampleCell(1, 0, ry: 0.8), _darkFg);

    // Col 2: CellFlags.inverse + explicit colors — still uniform inverted.
    expect(await harness.sampleCell(2, 0, ry: 0.2), _darkBg);
    expect(await harness.sampleCell(2, 0, ry: 0.8), _darkFg);

    // Col 3: empty space inside selection — solid darkFg (never legacySelection).
    expect(await harness.sampleCell(3, 0, ry: 0.5), _darkFg);

    // Col 4: outside selection — normal darkFg glyph on darkBg.
    expect(await harness.sampleCell(4, 0, ry: 0.2), _darkFg);
    expect(await harness.sampleCell(4, 0, ry: 0.8), _darkBg);
  });

  testWidgets('light theme selection inverts foreground and background',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _lightBg, foreground: _lightFg);

    await harness.pump(
      theme: theme,
      output: '\u2580 \u2580\r\n',
    );

    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(0, 0),
      harness.terminal.buffer.createAnchor(2, 0),
    );
    await tester.pump();

    // Selected glyph (top) is lightBg, selected fill (bottom) is lightFg.
    expect(await harness.sampleCell(0, 0, ry: 0.2), _lightBg);
    expect(await harness.sampleCell(0, 0, ry: 0.8), _lightFg);
    expect(await harness.sampleCell(1, 0, ry: 0.5), _lightFg);

    // Unselected cell stays lightFg glyph on lightBg.
    expect(await harness.sampleCell(2, 0, ry: 0.2), _lightFg);
    expect(await harness.sampleCell(2, 0, ry: 0.8), _lightBg);
  });

  testWidgets('selection follows OSC 10 and OSC 11 dynamic color overrides',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _darkBg, foreground: _darkFg);

    const oscFg = Color(0xFF112233);
    const oscBg = Color(0xFFDDEEFF);

    await harness.pump(
      theme: theme,
      output: '\u2580 \r\n',
    );
    final overrides = List<int>.filled(259, 0xffffffff);
    overrides[256] = 0x112233; // OSC 10 foreground
    overrides[257] = 0xDDEEFF; // OSC 11 background
    harness.terminal.setColorOverrides(overrides);

    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(0, 0),
      harness.terminal.buffer.createAnchor(2, 0),
    );
    await tester.pump();

    expect(await harness.sampleCell(0, 0, ry: 0.2), oscBg);
    expect(await harness.sampleCell(0, 0, ry: 0.8), oscFg);
    expect(await harness.sampleCell(1, 0, ry: 0.5), oscFg);
  });

  testWidgets(
      'underlines and link underlines inside selection paint in background color',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _darkBg, foreground: _darkFg);

    // Col 0..1: ANSI underlined text; col 3..17: detected URL link.
    await harness.pump(
      theme: theme,
      linkMode: TerminalLinkMode.underline,
      output: '\x1b[4;31mhi\x1b[0m https://a.com/x\r\n',
    );

    // Select col 0..10 (covers ANSI underline at col 0..1 and left half of URL).
    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(0, 0),
      harness.terminal.buffer.createAnchor(10, 0),
    );
    await tester.pump();

    // ANSI underline inside selection uses darkBg (visible on darkFg fill,
    // overriding the red ANSI foreground).
    expect(
      await harness.hasUnderlineBlendingToward(
        0,
        0,
        cellBackground: _darkFg,
        expectedUnderline: _darkBg,
      ),
      isTrue,
    );
    // Link underline inside selection uses darkBg over darkFg fill.
    expect(
      await harness.hasUnderlineBlendingToward(
        5,
        0,
        cellBackground: _darkFg,
        expectedUnderline: _darkBg,
      ),
      isTrue,
    );
    // Link underline outside selection stays darkFg over darkBg.
    expect(
      await harness.hasUnderlineBlendingToward(
        13,
        0,
        cellBackground: _darkBg,
        expectedUnderline: _darkFg,
      ),
      isTrue,
    );
  });

  testWidgets('unfocused terminal keeps the same inverted selection colors',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _darkBg, foreground: _darkFg);

    await harness.pump(
      theme: theme,
      autofocus: false,
      output: '\u2580 \r\n',
    );
    expect(harness.focusNode.hasFocus, isFalse);

    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(0, 0),
      harness.terminal.buffer.createAnchor(2, 0),
    );
    await tester.pump();

    expect(await harness.sampleCell(0, 0, ry: 0.2), _darkBg);
    expect(await harness.sampleCell(0, 0, ry: 0.8), _darkFg);
    expect(await harness.sampleCell(1, 0, ry: 0.5), _darkFg);
  });

  testWidgets('partial selection of a wide character keeps both halves clean',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _darkBg, foreground: _darkFg);

    // Write a 2-column CJK character at cols 0..1, followed by plain text.
    await harness.pump(
      theme: theme,
      output: '中ab\r\n',
    );

    // Select starting at col 1 (the trailing half of '中') through col 3.
    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(1, 0),
      harness.terminal.buffer.createAnchor(3, 0),
    );
    await tester.pump();

    // Col 0 left edge stays darkBg (unselected); col 2 right edge is darkFg.
    expect(await harness.sampleCell(0, 0, rx: 0.05, ry: 0.95), _darkBg);
    expect(await harness.sampleCell(2, 0, rx: 0.95, ry: 0.95), _darkFg);
  });

  testWidgets(
      'multi-line selection has no hairline seam between rows at fractional scroll offsets',
      (tester) async {
    final harness = _SelectionHarness(tester);
    addTearDown(harness.dispose);
    final theme = _makeTheme(background: _darkBg, foreground: _darkFg);

    // Populate enough rows to scroll smoothly into the middle of history.
    await harness.pump(
      theme: theme,
      output: List.generate(30, (i) => 'line $i').join('\r\n'),
    );

    // Select a multi-line range (with a partial first line, full middle lines,
    // and a partial last line) across rows 6..9.
    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(2, 6),
      harness.terminal.buffer.createAnchor(8, 9),
    );

    // Test multiple fractional scroll offsets (middle of scrollback).
    for (final fractional in [180.25, 180.5, 180.75, 180.37]) {
      harness.scrollController.jumpTo(fractional);
      await tester.pump();

      final boundary = harness.boundaryKey.currentContext!.findRenderObject()!
          as RenderRepaintBoundary;
      final startPt = boundary.globalToLocal(
        harness.render.localToGlobal(
          harness.render.getOffset(const CellOffset(4, 6)) +
              Offset(harness.render.cellSize.width * 0.5,
                  harness.render.cellSize.height * 0.5),
        ),
      );
      final endPt = boundary.globalToLocal(
        harness.render.localToGlobal(
          harness.render.getOffset(const CellOffset(4, 9)) +
              Offset(harness.render.cellSize.width * 0.5,
                  harness.render.cellSize.height * 0.5),
        ),
      );

      // Scan every vertical pixel in column 4 (blank space beyond 'line N'
      // after col 7? Wait: col 6 is space on single-digit lines — use col 7
      // where all of rows 6..9 are blank spaces, inside [2, 8)).
      final blankStart = boundary.globalToLocal(
        harness.render.localToGlobal(
          harness.render.getOffset(const CellOffset(7, 6)) +
              Offset(harness.render.cellSize.width * 0.5,
                  harness.render.cellSize.height * 0.5),
        ),
      );
      final px = blankStart.dx.floor();
      final yStart = startPt.dy.ceil();
      final yEnd = endPt.dy.floor();

      final seamColors = <(int y, Color color)>[];
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        for (var py = yStart; py <= yEnd; py++) {
          final offset = (py * image.width + px) * 4;
          final c = Color.fromARGB(
            bytes.getUint8(offset + 3),
            bytes.getUint8(offset),
            bytes.getUint8(offset + 1),
            bytes.getUint8(offset + 2),
          );
          if (c != _darkFg) {
            seamColors.add((py, c));
          }
        }
        image.dispose();
      });

      expect(
        seamColors,
        isEmpty,
        reason: 'Unexpected hairline seam at scrollOffset=$fractional: '
            '$seamColors',
      );
    }

    // Also verify block selection mode has no hairline seam at fractional scroll.
    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(6, 6),
      harness.terminal.buffer.createAnchor(10, 9),
      mode: SelectionMode.block,
    );
    harness.scrollController.jumpTo(180.5);
    await tester.pump();

    final boundary = harness.boundaryKey.currentContext!.findRenderObject()!
        as RenderRepaintBoundary;
    final startPt = boundary.globalToLocal(
      harness.render.localToGlobal(
        harness.render.getOffset(const CellOffset(7, 6)) +
            Offset(harness.render.cellSize.width * 0.5,
                harness.render.cellSize.height * 0.5),
      ),
    );
    final endPt = boundary.globalToLocal(
      harness.render.localToGlobal(
        harness.render.getOffset(const CellOffset(7, 9)) +
            Offset(harness.render.cellSize.width * 0.5,
                harness.render.cellSize.height * 0.5),
      ),
    );
    final blockSeams = <(int y, Color color)>[];
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final px = startPt.dx.floor();
      for (var py = startPt.dy.ceil(); py <= endPt.dy.floor(); py++) {
        final offset = (py * image.width + px) * 4;
        final c = Color.fromARGB(
          bytes.getUint8(offset + 3),
          bytes.getUint8(offset),
          bytes.getUint8(offset + 1),
          bytes.getUint8(offset + 2),
        );
        if (c != _darkFg) {
          blockSeams.add((py, c));
        }
      }
      image.dispose();
    });
    expect(blockSeams, isEmpty);

    // Non-overlapping 2-line selection (row 6 col 12..end, row 7 col 0..4):
    // unselected columns on each row must remain _darkBg.
    harness.controller.setSelection(
      harness.terminal.buffer.createAnchor(12, 6),
      harness.terminal.buffer.createAnchor(4, 7),
      mode: SelectionMode.line,
    );
    await tester.pump();
    expect(await harness.sampleCell(8, 6, ry: 0.5), _darkBg);
    expect(await harness.sampleCell(13, 6, ry: 0.5), _darkFg);
    expect(await harness.sampleCell(8, 7, ry: 0.5), _darkBg);
  });
}
