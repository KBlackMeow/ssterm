import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/core/input/keytab/keytab.dart';
import 'package:xterm/xterm.dart';

void main() {
  group('defaultInputHandler', () {
    test('supports numpad enter', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      terminal.keyInput(TerminalKey.numpadEnter);
      expect(output, ['\r']);
    });
  });

  group('arrow key encoding uses cursorKeysMode, not appKeypadMode', () {
    // Regression: when appKeypadMode is true but cursorKeysMode is false,
    // arrow keys must still use ANSI sequences (\E[A/B/C/D).  Previously
    // appKeypadMode was (incorrectly) used for appCursorKeys, which caused
    // vi to receive \EOB (ESC + 'O' + 'B') and misinterpret 'O' as the
    // "open line above" command, silently entering INSERT mode.

    test('sends ANSI arrows when only appKeypadMode is set', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      // Simulate a pager (e.g. `less`) that sets application keypad WITHOUT
      // setting application cursor keys.
      terminal.write('\x1b='); // ESC = → appKeypadMode = true
      expect(terminal.appKeypadMode, isTrue);
      expect(terminal.cursorKeysMode, isFalse);

      terminal.keyInput(TerminalKey.arrowUp);
      expect(output.last, equals('\x1b[A'),
          reason: 'up arrow must be ANSI when cursorKeysMode is false');

      terminal.keyInput(TerminalKey.arrowDown);
      expect(output.last, equals('\x1b[B'),
          reason: 'down arrow must be ANSI when cursorKeysMode is false');
    });

    test('sends application arrows only when cursorKeysMode is set', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      // Simulate vim/emacs that explicitly enables application cursor keys.
      terminal.write('\x1b[?1h'); // DEC 1 → cursorKeysMode = true
      expect(terminal.cursorKeysMode, isTrue);

      terminal.keyInput(TerminalKey.arrowUp);
      expect(output.last, equals('\x1bOA'),
          reason: 'up arrow must be application when cursorKeysMode is true');

      terminal.keyInput(TerminalKey.arrowDown);
      expect(output.last, equals('\x1bOB'),
          reason: 'down arrow must be application when cursorKeysMode is true');
    });

    test('entering alt buffer (1049) resets cursorKeysMode and appKeypadMode', () {
      final terminal = Terminal();

      // Shell had both modes active (e.g. after using less+vim).
      terminal.write('\x1b=');      // appKeypadMode = true
      terminal.write('\x1b[?1h');   // cursorKeysMode = true
      expect(terminal.appKeypadMode, isTrue);
      expect(terminal.cursorKeysMode, isTrue);

      terminal.write('\x1b[?1049h');
      expect(terminal.appKeypadMode, isFalse,
          reason: 'appKeypadMode must be reset on alt buffer entry');
      expect(terminal.cursorKeysMode, isFalse,
          reason: 'cursorKeysMode must be reset on alt buffer entry');
    });

    test('entering alt buffer (47) resets cursorKeysMode and appKeypadMode', () {
      final terminal = Terminal();
      terminal.write('\x1b=');
      terminal.write('\x1b[?1h');

      terminal.write('\x1b[?47h');
      expect(terminal.appKeypadMode, isFalse);
      expect(terminal.cursorKeysMode, isFalse);
    });
  });

  group('KeytabInputHandler', () {
    test('can insert modifier code', () {
      final handler = KeytabInputHandler(
        Keytab.parse(r'key Home +AnyMod : "\E[1;*H"'),
      );

      final terminal = Terminal(inputHandler: handler);

      late String output;

      terminal.onOutput = (data) {
        output = data;
      };

      terminal.keyInput(TerminalKey.home, ctrl: true);

      expect(output, '\x1b[1;5H');

      terminal.keyInput(TerminalKey.home, shift: true);

      expect(output, '\x1b[1;2H');
    });
  });

  group('enhanced keyboard protocols', () {
    test('encodes modifyOtherKeys at levels 1, 2 and 3', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      terminal.setModifyOtherKeys(1);
      terminal.keyInput(TerminalKey.keyA, alt: true);
      expect(output.last, '\x1b[27;3;97~');

      terminal.setModifyOtherKeys(2);
      terminal.keyInput(TerminalKey.keyA, ctrl: true);
      expect(output.last, '\x1b[27;5;97~');

      // Shift+letter at level 2 must not hijack plain uppercase text input.
      expect(terminal.keyInput(TerminalKey.keyA, shift: true), isFalse);

      // Shift+Enter at level 2 is encoded.
      terminal.keyInput(TerminalKey.enter, shift: true);
      expect(output.last, '\x1b[27;2;13~');

      terminal.setModifyOtherKeys(3);
      terminal.keyInput(TerminalKey.keyA);
      expect(output.last, '\x1b[27;1;97~');
    });

    test('encodes kitty disambiguation without breaking legacy controls', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      terminal.setKittyKeyboardFlags(1);

      terminal.keyInput(TerminalKey.escape);
      expect(output.last, '\x1b[27u');

      terminal.keyInput(TerminalKey.keyA, ctrl: true);
      expect(output.last, '\x1b[97;5u');

      // Unmodified Enter/Tab/Backspace stay legacy, while modified forms use CSI u.
      terminal.keyInput(TerminalKey.enter);
      expect(output.last, '\r');

      terminal.keyInput(TerminalKey.enter, shift: true);
      expect(output.last, '\x1b[13;2u');

      terminal.keyInput(TerminalKey.enter, ctrl: true);
      expect(output.last, '\x1b[13;5u');

      // Plain Shift+letter stays normal text input.
      expect(terminal.keyInput(TerminalKey.keyA, shift: true), isFalse);
    });

    test('encodes all keys when kitty report-all is enabled', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      terminal.setKittyKeyboardFlags(8);

      terminal.keyInput(TerminalKey.keyA);
      expect(output.last, '\x1b[97u');

      // Standard functional keys keep CSI encoding rather than bogus PUA codes.
      terminal.keyInput(TerminalKey.arrowUp);
      expect(output.last, '\x1b[A');

      terminal.keyInput(TerminalKey.arrowUp, shift: true);
      expect(output.last, '\x1b[1;2A');

      terminal.keyInput(TerminalKey.f13);
      expect(output.last, '\x1b[57376u');

      terminal.keyInput(TerminalKey.enter);
      expect(output.last, '\x1b[13u');
    });
  });
}
