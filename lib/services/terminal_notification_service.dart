import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:window_manager/window_manager.dart';

typedef NotificationSender = Future<void> Function(String title, String body);
typedef WindowFocusCheck = Future<bool> Function();

/// Delivers OSC 9 / 777 / 99 desktop notifications when the SSTerm window is
/// unfocused, with basic deduplication and rate limiting so noisy scripts
/// cannot spam the OS notification center.
class TerminalNotificationService {
  TerminalNotificationService({
    NotificationSender? sender,
    WindowFocusCheck? isWindowFocused,
    DateTime Function()? now,
    this.minInterval = const Duration(seconds: 2),
    this.duplicateWindow = const Duration(seconds: 5),
    this.defaultTitle = 'SSTerm',
  }) : _sender = sender ?? _sendNativeNotification,
       _isWindowFocused = isWindowFocused ?? _defaultWindowFocused,
       _now = now ?? DateTime.now;

  static final TerminalNotificationService instance =
      TerminalNotificationService();

  final NotificationSender _sender;
  final WindowFocusCheck _isWindowFocused;
  final DateTime Function() _now;
  final Duration minInterval;
  final Duration duplicateWindow;
  final String defaultTitle;

  DateTime? _lastSentAt;
  String? _lastKey;

  /// Dispatches a notification if the platform supports desktop notifications,
  /// the window is not currently focused, and rate/dedupe limits allow it.
  Future<bool> notify({required String title, required String body}) async {
    final normalizedTitle = title.trim().isEmpty ? defaultTitle : title.trim();
    final normalizedBody = body.trim();
    if (normalizedBody.isEmpty && title.trim().isEmpty) return false;

    final focused = await _safeIsFocused();
    if (focused) return false;

    final current = _now();
    final key = '$normalizedTitle\x00$normalizedBody';
    if (_lastSentAt != null) {
      final elapsed = current.difference(_lastSentAt!);
      if (elapsed < minInterval) return false;
      if (_lastKey == key && elapsed < duplicateWindow) return false;
    }

    _lastSentAt = current;
    _lastKey = key;
    try {
      await _sender(normalizedTitle, normalizedBody);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _safeIsFocused() async {
    try {
      return await _isWindowFocused();
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _defaultWindowFocused() async {
    if (kIsWeb || !(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
      return true;
    }
    return windowManager.isFocused();
  }

  static Future<void> _sendNativeNotification(String title, String body) async {
    if (kIsWeb) return;
    if (Platform.isMacOS) {
      final escapedTitle = _escapeAppleScript(title);
      final escapedBody = _escapeAppleScript(body);
      await Process.run('osascript', [
        '-e',
        'display notification "$escapedBody" with title "$escapedTitle"',
      ]);
      return;
    }
    if (Platform.isLinux) {
      await Process.run('notify-send', [
        '--app-name=SSTerm',
        title,
        if (body.isNotEmpty) body,
      ]);
      return;
    }
    if (Platform.isWindows) {
      final escapedTitle = _escapePowerShell(title);
      final escapedBody = _escapePowerShell(body);
      await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '''
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
\$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
\$xml.LoadXml('<toast><visual><binding template="ToastGeneric"><text>$escapedTitle</text><text>$escapedBody</text></binding></visual></toast>')
\$toast = [Windows.UI.Notifications.ToastNotification]::new(\$xml)
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('SSTerm').Show(\$toast)
''',
      ]);
    }
  }

  static String _escapeAppleScript(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');

  static String _escapePowerShell(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}
