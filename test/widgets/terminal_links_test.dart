import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/models/terminal_settings.dart';
import 'package:ssterm/widgets/terminal_links.dart';
import 'package:ssterm/widgets/terminal_surface.dart';
import 'package:xterm/xterm.dart';

const _url = 'https://a.com/x';
const _disguised = 'https://google.com@evil.com/x';

const _desktop = TargetPlatformVariant({TargetPlatform.macOS});
const _mobile = TargetPlatformVariant({TargetPlatform.android});

class _Harness {
  _Harness(this.tester);

  final WidgetTester tester;
  final terminal = Terminal();
  final controller = TerminalController();
  final launched = <String>[];
  final clipboard = <String>[];
  var launchSucceeds = true;

  Future<void> pump({String url = _url, TerminalSettings? settings}) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalSurface(
            terminal: terminal,
            settings: settings ?? TerminalSettings(cursorBlink: false),
            contextMenu: TerminalContextMenuConfig(controller: controller),
            linkLauncher: (uri) async {
              launched.add(uri.toString());
              return launchSucceeds;
            },
          ),
        ),
      ),
    );
    terminal.write('see $url here');
    await tester.pump();
  }

  Offset cell(int x) {
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    return render.localToGlobal(
      render.getOffset(CellOffset(x, 0)) + render.cellSize.center(Offset.zero),
    );
  }

  Offset get onLink => cell(8);

  Offset get offLink => cell(1);

  Future<void> modifierClick(Offset position) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tapAt(position, kind: PointerDeviceKind.mouse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> rightClick(Offset position) async {
    await tester.tapAt(
      position,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 500));
  }
}

void main() {
  group('elideTerminalUrl', () {
    test('keeps short addresses as they are', () {
      expect(elideTerminalUrl(_url), _url);
    });

    test('shortens the path but never the host', () {
      final url = 'https://a.com/start/${'x' * 300}/end?q=1';
      final shown = elideTerminalUrl(url);

      expect(shown.length, 96);
      expect(shown, startsWith('https://a.com/start/'));
      expect(shown, endsWith('/end?q=1'));
      expect(shown, contains('…'));

      final longHost = 'https://${'a' * 120}.com';
      expect(elideTerminalUrl('$longHost/path'), startsWith(longHost));
      expect(elideTerminalUrl('$longHost/${'p' * 50}'), '$longHost/…');
    });
  });

  test('reports the real host of an address with a user part', () {
    expect(disguisedTerminalLinkHost(_disguised), 'evil.com');
    expect(disguisedTerminalLinkHost(_url), isNull);
    expect(disguisedTerminalLinkHost('https://a.com/@user'), isNull);
  });

  test('persists the link settings, with detection on by default', () {
    final defaults = TerminalSettings.fromJson({});
    expect(defaults.detectLinks, isTrue);
    expect(defaults.linkUnderlineOnHoverOnly, isFalse);

    final saved = TerminalSettings.fromJson(
      TerminalSettings()
          .copyWith(detectLinks: false, linkUnderlineOnHoverOnly: true)
          .toJson(),
    );
    expect(saved.detectLinks, isFalse);
    expect(saved.linkUnderlineOnHoverOnly, isTrue);
  });

  test('has no hover-only mode on touch platforms', () {
    final settings = TerminalSettings(linkUnderlineOnHoverOnly: true);

    expect(
      settings.resolveLinkMode(touch: false),
      TerminalLinkMode.underlineOnHover,
    );
    expect(settings.resolveLinkMode(touch: true), TerminalLinkMode.underline);
    expect(
      settings.copyWith(detectLinks: false).resolveLinkMode(touch: true),
      TerminalLinkMode.disabled,
    );
  });

  testWidgets('shows a tooltip after the mouse rests on a link', (
    tester,
  ) async {
    final harness = _Harness(tester);
    await harness.pump();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: harness.offLink);

    await mouse.moveTo(harness.onLink);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(TerminalLinkTooltip), findsNothing);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text(_url), findsOneWidget);
    expect(find.text('⌘+Click to open'), findsOneWidget);

    await mouse.moveTo(harness.offLink);
    await tester.pump();
    expect(find.byType(TerminalLinkTooltip), findsNothing);
    await mouse.removePointer();
  }, variant: _desktop);

  testWidgets('shows the tooltip at once with the modifier, until a click', (
    tester,
  ) async {
    final harness = _Harness(tester);
    await harness.pump();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: harness.offLink);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);

    await mouse.moveTo(harness.onLink);
    await tester.pump();
    expect(find.byType(TerminalLinkTooltip), findsOneWidget);

    await mouse.down(harness.onLink);
    await mouse.up();
    await tester.pump();
    expect(find.byType(TerminalLinkTooltip), findsNothing);
    expect(harness.launched, [_url]);

    // Releasing the key does not bring the dismissed tooltip back.
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(TerminalLinkTooltip), findsNothing);
    await mouse.removePointer();
  }, variant: _desktop);

  testWidgets('says so when a link cannot be opened', (tester) async {
    final harness = _Harness(tester)..launchSucceeds = false;
    await harness.pump();

    await harness.modifierClick(harness.onLink);

    expect(find.text('Could not open $_url'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('asks before opening an address with a user part', (
    tester,
  ) async {
    final harness = _Harness(tester);
    await harness.pump(url: _disguised);

    await harness.modifierClick(harness.onLink);
    await tester.pumpAndSettle();
    expect(find.text('This link goes to evil.com'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(harness.launched, isEmpty);

    await harness.modifierClick(harness.onLink);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(harness.launched, [_disguised]);
  }, variant: _desktop);

  testWidgets('offers to open or copy a link on right click', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await harness.rightClick(harness.onLink);
    await tester.tap(find.text('Copy Link'));
    await tester.pumpAndSettle();
    expect(harness.clipboard, [_url]);

    await harness.rightClick(harness.onLink);
    await tester.tap(find.text('Open Link'));
    await tester.pumpAndSettle();
    expect(harness.launched, [_url]);

    await harness.rightClick(harness.offLink);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Open Link'), findsNothing);
  }, variant: _desktop);

  testWidgets('copies a selection over a link as plain text', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();
    tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal
        .selectCharactersFromCellOffset(
          const CellOffset(0, 0),
          const CellOffset(23, 0),
        );

    await harness.rightClick(harness.onLink);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();

    expect(harness.clipboard, ['see $_url here']);
  }, variant: _desktop);

  testWidgets('leaves links alone when detection is off', (tester) async {
    final harness = _Harness(tester);
    await harness.pump(
      settings: TerminalSettings(cursorBlink: false, detectLinks: false),
    );

    await harness.modifierClick(harness.onLink);
    await harness.rightClick(harness.onLink);

    expect(harness.launched, isEmpty);
    expect(find.text('Open Link'), findsNothing);
  }, variant: _desktop);

  testWidgets('asks what to do with a tapped link on touch', (tester) async {
    final harness = _Harness(tester);
    await harness.pump();

    await tester.tapAt(harness.onLink);
    await tester.pumpAndSettle();
    expect(find.text(_url), findsOneWidget);
    expect(harness.launched, isEmpty);
    await tester.tap(find.text('Copy Link'));
    await tester.pumpAndSettle();
    expect(harness.clipboard, [_url]);

    await tester.tapAt(harness.onLink);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open Link'));
    await tester.pumpAndSettle();
    expect(harness.launched, [_url]);
  }, variant: _mobile);

  testWidgets('warns about a user part in the touch sheet only', (
    tester,
  ) async {
    final harness = _Harness(tester);
    await harness.pump(url: _disguised);

    await tester.tapAt(harness.onLink);
    await tester.pumpAndSettle();
    expect(find.text('This link goes to evil.com'), findsOneWidget);
    await tester.tap(find.text('Open Link'));
    await tester.pumpAndSettle();

    expect(find.text('Open Link?'), findsNothing);
    expect(harness.launched, [_disguised]);
  }, variant: _mobile);
}
