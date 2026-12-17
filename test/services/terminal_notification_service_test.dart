import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/terminal_notification_service.dart';

void main() {
  test('delivers notifications only when unfocused and applies rate/dedupe', () async {
    var focused = false;
    var now = DateTime(2026, 12, 17, 15, 0, 0);
    final sent = <(String, String)>[];

    final service = TerminalNotificationService(
      isWindowFocused: () async => focused,
      now: () => now,
      sender: (title, body) async => sent.add((title, body)),
      minInterval: const Duration(seconds: 2),
      duplicateWindow: const Duration(seconds: 5),
    );

    // Focused window suppresses notification.
    focused = true;
    expect(await service.notify(title: '', body: 'Done'), isFalse);
    expect(sent, isEmpty);

    // Unfocused window delivers with default title when empty.
    focused = false;
    expect(await service.notify(title: '', body: 'Done'), isTrue);
    expect(sent, [('SSTerm', 'Done')]);

    // Rate-limited within 2 seconds.
    now = now.add(const Duration(seconds: 1));
    expect(await service.notify(title: 'Build', body: 'Passed'), isFalse);
    expect(sent, hasLength(1));

    // Duplicate message suppressed within 5 seconds even after minInterval.
    now = now.add(const Duration(seconds: 2));
    expect(await service.notify(title: '', body: 'Done'), isFalse);
    expect(sent, hasLength(1));

    // Different message allowed after minInterval.
    expect(await service.notify(title: 'Build', body: 'Passed'), isTrue);
    expect(sent, [('SSTerm', 'Done'), ('Build', 'Passed')]);
  });
}
