import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/models/agent_config.dart';
import 'package:ssterm/models/terminal_settings.dart';
import 'package:ssterm/models/terminal_theme_codec.dart';
import 'package:ssterm/models/terminal_theme_presets.dart';
import 'package:ssterm/views/settings/settings_sheet.dart';
import 'package:ssterm/widgets/terminal_preview.dart';

TextSpan _findSelectSpan(WidgetTester tester) {
  for (final widget in tester.widgetList<Text>(find.byType(Text))) {
    final span = widget.textSpan;
    if (span is TextSpan) {
      final found = _walkSpan(span, 'select');
      if (found != null) return found;
    }
  }
  fail('Could not find "select" TextSpan inside TerminalPreview');
}

TextSpan? _walkSpan(InlineSpan span, String target) {
  if (span is TextSpan) {
    if (span.text == target) return span;
    final children = span.children;
    if (children != null) {
      for (final child in children) {
        final match = _walkSpan(child, target);
        if (match != null) return match;
      }
    }
  }
  return null;
}

Future<void> _mockPackageInfo(WidgetTester tester) async {
  const channel = MethodChannel('dev.fluttercommunity.plus/package_info');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    channel,
    (call) async => <String, dynamic>{
      'appName': 'ssterm',
      'packageName': 'ssterm',
      'version': '1.0.0',
      'buildNumber': '1',
      'buildSignature': '',
      'installerStore': null,
    },
  );
  addTearDown(() {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    );
  });
}

void main() {
  testWidgets(
    'TerminalPreview renders select swatch inverted for dark and light themes',
    (tester) async {
      for (final presetId in [
        'vscodeDark',
        'vscodeLight',
        'macTerminalBasic',
      ]) {
        final settings = TerminalSettings(
          themePresetId: presetId,
          cursorBlink: false,
        );
        final resolved = settings.resolveTheme();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TerminalPreview(settings: settings)),
          ),
        );

        final selectSpan = _findSelectSpan(tester);
        expect(
          selectSpan.style?.backgroundColor,
          resolved.foreground,
          reason: '$presetId selection background should match foreground',
        );
        expect(
          selectSpan.style?.color,
          resolved.background,
          reason: '$presetId selection text should match background',
        );
        expect(resolved.selection, resolved.foreground);
      }
    },
  );

  test('legacy custom theme JSON with old selection still parses and inverts', () {
    final legacyJson = TerminalThemeCodec.themeToJson(
      TerminalThemePresets.vscodeDark,
    )..['selection'] = '#FF264F78';

    final loaded = TerminalSettings.fromJson({
      'themePreset': 'custom',
      'customTheme': legacyJson,
    });
    final resolved = loaded.resolveTheme();
    expect(resolved.selection, resolved.foreground);
    expect(resolved.selection, isNot(const Color(0xFF264F78)));
  });

  testWidgets('Settings Appearance Colors omits the Selection picker row', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _mockPackageInfo(tester);

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          settings: TerminalSettings(cursorBlink: false),
          onChanged: (_) {},
          agent: AgentConfig(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ListTile, 'Foreground'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Background'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Cursor'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Selection'), findsNothing);
  });
}
