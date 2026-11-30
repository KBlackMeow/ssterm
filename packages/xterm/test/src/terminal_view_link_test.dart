import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

const _url = 'https://a.com/x';
const _output = 'see $_url here';

const _desktop = TargetPlatformVariant({TargetPlatform.macOS});
const _mobile = TargetPlatformVariant({TargetPlatform.android});

class _Harness {
  _Harness(this.tester);

  final WidgetTester tester;
  final terminal = Terminal(maxLines: 200);
  final controller = TerminalController();
  final scrollController = ScrollController();
  final boundaryKey = GlobalKey();
  final opened = <String>[];
  final hovers = <TerminalLinkHover?>[];
  final sent = <String>[];

  Future<void> pump({
    TerminalLinkMode mode = TerminalLinkMode.underline,
    String output = _output,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 600,
            height: 200,
            child: RepaintBoundary(
              key: boundaryKey,
              child: TerminalView(
                terminal,
                controller: controller,
                scrollController: scrollController,
                cursorBlink: false,
                // Keeps the glyphs of the test font, which are solid blocks,
                // away from the bottom of the cell.
                textStyle: const TerminalStyle(height: 2),
                linkMode: mode,
                onOpenLink: opened.add,
                onLinkHover: hovers.add,
              ),
            ),
          ),
        ),
      ),
    );
    terminal.onOutput = sent.add;
    terminal.write(output);
    await tester.pump();
  }

  TerminalViewState get view => tester.state(find.byType(TerminalView));

  /// The center of the cell at [x], [y] of the buffer.
  Offset cell(int x, [int y = 0]) {
    final render = view.renderTerminal;
    return render.localToGlobal(
      render.getOffset(CellOffset(x, y)) + render.cellSize.center(Offset.zero),
    );
  }

  Offset get onLink => cell(8);

  Offset get offLink => cell(1);

  Future<void> click(
    Offset position, {
    PointerDeviceKind kind = PointerDeviceKind.mouse,
  }) async {
    await tester.tapAt(position, kind: kind);
    // Let the double tap window close.
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> holdModifier() =>
      tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);

  Future<void> releaseModifier() =>
      tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);

  /// Whether anything is drawn along the bottom of the cell at [x] of row 0.
  Future<bool> isUnderlined(int x) async {
    final render = view.renderTerminal;
    final boundary = boundaryKey.currentContext!.findRenderObject()!
        as RenderRepaintBoundary;
    final bottomLeft = boundary.globalToLocal(
      render.localToGlobal(
        render.getOffset(CellOffset(x, 0)) +
            Offset(0, render.cellSize.height - 1),
      ),
    );
    var covered = 0;
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final background = bytes.getUint32(0);
      final width = render.cellSize.width.floor();
      // A one pixel line centered on a pixel edge covers the rows around it.
      for (var dy = -1; dy <= 0; dy++) {
        var run = 0;
        for (var dx = 0; dx < width; dx++) {
          final px = bottomLeft.dx.ceil() + dx;
          final py = bottomLeft.dy.floor() + dy;
          if (bytes.getUint32((py * image.width + px) * 4) != background) run++;
        }
        if (run == width) covered++;
      }
      image.dispose();
    });
    return covered > 0;
  }
}

void main() {
  testWidgets('underlines links without touching the buffer', (tester) async {
    final harness = _Harness(tester);
    await harness.pump(mode: TerminalLinkMode.disabled);
    expect(await harness.isUnderlined(8), isFalse);
    final cells = List.of(harness.terminal.buffer.lines[0].data);

    await harness.pump(output: '');

    expect(await harness.isUnderlined(4), isTrue);
    expect(await harness.isUnderlined(18), isTrue);
    expect(await harness.isUnderlined(1), isFalse);
    expect(await harness.isUnderlined(21), isFalse);
    expect(harness.terminal.buffer.lines[0].data, cells);
  }, variant: _desktop);

  testWidgets('in hover mode underlines only the link under the mouse',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump(mode: TerminalLinkMode.underlineOnHover);
    expect(await harness.isUnderlined(8), isFalse);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: harness.offLink);
    await mouse.moveTo(harness.onLink);
    await tester.pump();
    expect(await harness.isUnderlined(8), isTrue);

    await mouse.moveTo(harness.offLink);
    await tester.pump();
    expect(await harness.isUnderlined(8), isFalse);
    await mouse.removePointer();
  }, variant: _desktop);

  testWidgets('opens a link only on a click with the modifier held',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await harness.click(harness.onLink);
    expect(harness.opened, isEmpty);

    await harness.holdModifier();
    await harness.click(harness.offLink);
    expect(harness.opened, isEmpty);

    await harness.click(harness.onLink);
    expect(harness.opened, [_url]);
    await harness.releaseModifier();
  }, variant: _desktop);

  testWidgets('uses Control outside macOS', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await harness.click(harness.onLink);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

    expect(harness.opened, [_url]);
  }, variant: const TargetPlatformVariant({TargetPlatform.linux}));

  testWidgets('a modifier click leaves the selection alone', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();
    harness.view.renderTerminal.selectCharactersFromCellOffset(
      const CellOffset(0, 0),
      const CellOffset(2, 0),
    );
    final selection = harness.controller.selection;

    await harness.holdModifier();
    await harness.click(harness.onLink);
    await harness.releaseModifier();

    expect(harness.opened, [_url]);
    expect(harness.controller.selection, selection);
  }, variant: _desktop);

  testWidgets('a double modifier click does not select a word', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await harness.holdModifier();
    await tester.tapAt(harness.onLink, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 80));
    await harness.click(harness.onLink);
    await harness.releaseModifier();

    expect(harness.controller.selection, isNull);
  }, variant: _desktop);

  testWidgets('dragging from a link selects text and opens nothing',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await harness.holdModifier();
    final mouse = await tester.startGesture(
      harness.cell(4),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(harness.cell(12));
    await mouse.moveTo(harness.cell(18));
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 500));
    await harness.releaseModifier();

    expect(harness.opened, isEmpty);
    expect(
      harness.terminal.buffer.getText(harness.controller.selection!),
      _url,
    );
  }, variant: _desktop);

  testWidgets('keeps a modifier click on a link from a program using the mouse',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump(output: '\x1b[?1002h\x1b[?1006h$_output');

    await harness.holdModifier();
    final mouse = await tester.startGesture(
      harness.onLink,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(const Offset(1, 0));
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(harness.opened, [_url]);
    expect(harness.sent, isEmpty);

    await harness.click(harness.offLink);
    expect(harness.sent, isNotEmpty);
    await harness.releaseModifier();

    // Without the modifier the program receives clicks on links too.
    harness.sent.clear();
    await harness.click(harness.onLink);
    expect(harness.sent, isNotEmpty);
    expect(harness.opened, [_url]);
  }, variant: _desktop);

  testWidgets('does nothing when links are disabled', (tester) async {
    final harness = _Harness(tester);
    await harness.pump(mode: TerminalLinkMode.disabled);

    await harness.holdModifier();
    await harness.click(harness.onLink);
    await harness.releaseModifier();

    expect(harness.opened, isEmpty);
  }, variant: _desktop);

  testWidgets('pressing the modifier does not scroll away from a link',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump(output: '$_output\r\n${'line\r\n' * 60}');
    harness.scrollController.jumpTo(0);
    await tester.pump();

    for (final key in [
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.controlLeft,
    ]) {
      await tester.sendKeyDownEvent(key);
      await tester.pump();
      expect(harness.scrollController.offset, 0);
      await tester.sendKeyUpEvent(key);
    }

    await harness.holdModifier();
    await harness.click(harness.onLink);
    await harness.releaseModifier();
    expect(harness.opened, [_url]);
  }, variant: _desktop);

  testWidgets('reports hovering, the modifier, and text moving away',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump();
    MouseCursor cursor() =>
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1)!;

    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await mouse.addPointer(location: harness.offLink);
    await mouse.moveTo(harness.onLink);
    await tester.pump();
    expect(harness.hovers.single!.url, _url);
    expect(harness.hovers.single!.modifierPressed, isFalse);
    expect(cursor(), SystemMouseCursors.text);

    // Moving within the link is not a new hover.
    await mouse.moveTo(harness.cell(9));
    expect(harness.hovers, hasLength(1));

    await harness.holdModifier();
    await tester.pump();
    expect(harness.hovers.last!.modifierPressed, isTrue);
    expect(cursor(), SystemMouseCursors.click);

    await harness.releaseModifier();
    await tester.pump();
    expect(harness.hovers.last!.modifierPressed, isFalse);
    expect(cursor(), SystemMouseCursors.text);

    // The program overwrites the link under a mouse that stays still.
    harness.terminal.write('\r\x1b[2Kplain text');
    await tester.pump();
    await tester.pump();
    expect(harness.hovers.last, isNull);
    await mouse.removePointer();
  }, variant: _desktop);

  testWidgets('finds links in history shown behind a full screen program',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump(output: '$_output\r\n${'line\r\n' * 60}');
    harness.terminal.write('\x1b[?1049h\x1b[Hfull screen');
    await tester.pump();
    final onScreen = harness.view.renderTerminal.localToGlobal(
      harness.view.renderTerminal.cellSize.center(Offset.zero) +
          Offset(harness.view.renderTerminal.cellSize.width * 8, 0),
    );
    expect(harness.view.linkAt(onScreen), isNull);

    harness.scrollController.jumpTo(0);
    await tester.pump();

    expect(harness.view.linkAt(onScreen)!.url, _url);
  }, variant: _desktop);

  testWidgets('does not treat blank space as part of a link', (tester) async {
    final harness = _Harness(tester);
    await harness.pump(output: _url);
    final render = harness.view.renderTerminal;

    expect(harness.view.linkAt(harness.cell(2))!.url, _url);
    expect(harness.view.linkAt(harness.cell(30)), isNull);
    expect(harness.view.linkAt(harness.cell(2, 3)), isNull);
    expect(
      harness.view.linkAt(render.localToGlobal(const Offset(5, -3))),
      isNull,
    );
  }, variant: _desktop);

  testWidgets('opens a tapped link on touch platforms', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await harness.click(harness.onLink, kind: PointerDeviceKind.touch);

    expect(harness.opened, [_url]);
  }, variant: _mobile);

  testWidgets('on touch the first tap only clears a selection', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();
    harness.view.renderTerminal.selectCharactersFromCellOffset(
      const CellOffset(0, 0),
      const CellOffset(2, 0),
    );

    await harness.click(harness.onLink, kind: PointerDeviceKind.touch);
    expect(harness.opened, isEmpty);
    expect(harness.controller.selection, isNull);

    await harness.click(harness.onLink, kind: PointerDeviceKind.touch);
    expect(harness.opened, [_url]);
  }, variant: _mobile);

  testWidgets('a tapped link is not reported to a program using the mouse',
      (tester) async {
    final harness = _Harness(tester);
    await harness.pump(output: '\x1b[?1000h\x1b[?1006h$_output');

    await harness.click(harness.onLink, kind: PointerDeviceKind.touch);

    expect(harness.opened, [_url]);
    expect(harness.sent, isEmpty);
  }, variant: _mobile);

  testWidgets('a long press on a link still selects text', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await tester.longPressAt(harness.onLink);
    await tester.pump(const Duration(milliseconds: 500));

    expect(harness.opened, isEmpty);
    expect(harness.controller.selection, isNotNull);
  }, variant: _mobile);
}
