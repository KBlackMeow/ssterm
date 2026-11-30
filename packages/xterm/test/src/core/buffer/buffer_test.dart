import 'package:test/test.dart';
import 'package:xterm/xterm.dart';

void main() {
  group('Buffer.getText()', () {
    test('should return the text', () {
      final terminal = Terminal();
      terminal.write('Hello World');
      expect(terminal.buffer.getText(), startsWith('Hello World'));
    });

    test('can handle line wrap', () {
      final terminal = Terminal();
      terminal.resize(10, 10);

      final line1 = 'This is a long line that should wrap';
      final line2 = 'This is a short line';
      final line3 = 'This is a long long long long line that should wrap';
      final line4 = 'Short';

      terminal.write('$line1\r\n');
      terminal.write('$line2\r\n');
      terminal.write('$line3\r\n');
      terminal.write('$line4\r\n');

      final lines = terminal.buffer.getText().split('\n');
      expect(lines[0], line1);
      expect(lines[1], line2);
      expect(lines[2], line3);
      expect(lines[3], line4);
    });

    test('can handle negative start', () {
      final terminal = Terminal();

      terminal.write('Hello World');

      expect(
        terminal.buffer.getText(
          BufferRangeLine(CellOffset(-100, -100), CellOffset(100, 100)),
        ),
        startsWith('Hello World'),
      );
    });

    test('can handle invalid end', () {
      final terminal = Terminal();

      terminal.write('Hello World');

      expect(
        terminal.buffer.getText(
          BufferRangeLine(CellOffset(0, 0), CellOffset(100, 100)),
        ),
        startsWith('Hello World'),
      );
    });

    test('can handle reversed range', () {
      final terminal = Terminal();

      terminal.write('Hello World');

      expect(
        terminal.buffer.getText(
          BufferRangeLine(CellOffset(5, 5), CellOffset(0, 0)),
        ),
        startsWith('Hello World'),
      );
    });

    test('can handle block range', () {
      final terminal = Terminal();

      terminal.write('Hello World\r\n');
      terminal.write('Nice to meet you\r\n');

      expect(
        terminal.buffer.getText(
          BufferRangeBlock(CellOffset(2, 0), CellOffset(5, 1)),
        ),
        startsWith('llo\nce '),
      );
    });
  });

  group('wide cell replacement', () {
    test('clears a wide glyph when its trailing cell is overwritten', () {
      final terminal = Terminal()..resize(10, 1);
      terminal.write('😀');
      terminal.write('\r\x1b[1CX');

      final line = terminal.buffer.lines[0];
      expect(line.getCodePoint(0), equals(0));
      expect(line.getCodePoint(1), equals('X'.codeUnitAt(0)));
    });

    test(
        'clears a wide glyph trailing cell when its leading cell is overwritten',
        () {
      final terminal = Terminal()..resize(10, 1);
      terminal.write('😀');
      terminal.write('\rX');

      final line = terminal.buffer.lines[0];
      expect(line.getCodePoint(0), equals('X'.codeUnitAt(0)));
      expect(line.getCodePoint(1), equals(0));
    });
  });

  group('Buffer.resize()', () {
    test('should resize the buffer', () {
      final terminal = Terminal();
      terminal.resize(10, 10);

      expect(terminal.viewWidth, 10);
      expect(terminal.viewHeight, 10);

      for (var i = 0; i < terminal.lines.length; i++) {
        final line = terminal.lines[i];
        expect(line.length, 10);
      }

      terminal.resize(20, 20);

      expect(terminal.viewWidth, 20);
      expect(terminal.viewHeight, 20);

      for (var i = 0; i < terminal.lines.length; i++) {
        final line = terminal.lines[i];
        expect(line.length, 20);
      }
    });
  });

  group('Buffer.deleteLines()', () {
    test('works', () {
      final terminal = Terminal();
      terminal.resize(10, 10);

      for (var i = 1; i <= 10; i++) {
        terminal.write('line$i');

        if (i < 10) {
          terminal.write('\r\n');
        }
      }

      terminal.setMargins(3, 7);
      terminal.setCursor(0, 5);

      terminal.buffer.deleteLines(1);

      expect(terminal.buffer.lines[2].toString(), 'line3');
      expect(terminal.buffer.lines[3].toString(), 'line4');
      expect(terminal.buffer.lines[4].toString(), 'line5');
      expect(terminal.buffer.lines[5].toString(), 'line7');
      expect(terminal.buffer.lines[6].toString(), 'line8');
      expect(terminal.buffer.lines[7].toString(), '');
      expect(terminal.buffer.lines[8].toString(), 'line9');
      expect(terminal.buffer.lines[9].toString(), 'line10');
    });

    test('keeps moved lines attached', () {
      final terminal = Terminal();
      terminal.resize(10, 10);

      for (var i = 1; i <= 10; i++) {
        terminal.write('line$i');

        if (i < 10) {
          terminal.write('\r\n');
        }
      }

      terminal.setMargins(3, 7);
      terminal.setCursor(0, 5);

      terminal.buffer.deleteLines(1);

      for (var i = 0; i < terminal.buffer.lines.length; i++) {
        expect(terminal.buffer.lines[i].attached, isTrue, reason: 'line $i');
      }
    });
  });

  group('Buffer.insertLines()', () {
    test('works', () {
      final terminal = Terminal();

      for (var i = 0; i < 10; i++) {
        terminal.write('line$i\r\n');
      }

      print(terminal.buffer);

      terminal.setMargins(2, 6);
      terminal.setCursor(0, 4);

      print(terminal.buffer.absoluteCursorY);

      terminal.buffer.insertLines(1);

      print(terminal.buffer);

      expect(terminal.buffer.lines[3].toString(), 'line3');
      expect(terminal.buffer.lines[4].toString(), ''); // inserted
      expect(terminal.buffer.lines[5].toString(), 'line4'); // moved
      expect(terminal.buffer.lines[6].toString(), 'line5'); // moved
      expect(terminal.buffer.lines[7].toString(), 'line7');
    });

    test('has no effect if cursor is out of scroll region', () {
      final terminal = Terminal();

      for (var i = 0; i < 10; i++) {
        terminal.write('line$i\r\n');
      }

      terminal.setMargins(2, 6);
      terminal.setCursor(0, 1);

      terminal.buffer.insertLines(1);

      expect(terminal.buffer.lines[2].toString(), 'line2');
      expect(terminal.buffer.lines[3].toString(), 'line3');
      expect(terminal.buffer.lines[4].toString(), 'line4');
      expect(terminal.buffer.lines[5].toString(), 'line5');
      expect(terminal.buffer.lines[6].toString(), 'line6');
      expect(terminal.buffer.lines[7].toString(), 'line7');
    });
  });

  group('Buffer.getWordBoundary supports custom word separators', () {
    test('can set word separators', () {
      final terminal = Terminal(wordSeparators: {'o'.codeUnitAt(0)});

      terminal.write('Hello World');

      expect(
        terminal.mainBuffer.getWordBoundary(CellOffset(0, 0)),
        BufferRangeLine(CellOffset(0, 0), CellOffset(4, 0)),
      );

      expect(
        terminal.mainBuffer.getWordBoundary(CellOffset(5, 0)),
        BufferRangeLine(CellOffset(5, 0), CellOffset(7, 0)),
      );
    });
  });

  test('does not delete lines beyond the scroll region', () {
    final terminal = Terminal();
    terminal.resize(10, 10);

    for (var i = 1; i <= 10; i++) {
      terminal.write('line$i');

      if (i < 10) {
        terminal.write('\r\n');
      }
    }

    terminal.setMargins(3, 7);
    terminal.setCursor(0, 5);

    terminal.buffer.deleteLines(20);

    expect(terminal.buffer.lines[2].toString(), 'line3');
    expect(terminal.buffer.lines[3].toString(), 'line4');
    expect(terminal.buffer.lines[4].toString(), 'line5');
    expect(terminal.buffer.lines[5].toString(), '');
    expect(terminal.buffer.lines[6].toString(), '');
    expect(terminal.buffer.lines[7].toString(), '');
    expect(terminal.buffer.lines[8].toString(), 'line9');
    expect(terminal.buffer.lines[9].toString(), 'line10');
  });

  group('Buffer scroll region movement', () {
    test('scrollUp keeps moved lines attached', () {
      final terminal = Terminal();
      terminal.resize(10, 5);

      for (var i = 1; i <= 5; i++) {
        terminal.write('line$i');

        if (i < 5) {
          terminal.write('\r\n');
        }
      }

      terminal.buffer.scrollUp(1);

      expect(terminal.buffer.lines[0].toString(), 'line2');
      expect(terminal.buffer.lines[3].toString(), 'line5');
      expect(terminal.buffer.lines[4].toString(), '');

      for (var i = 0; i < terminal.buffer.lines.length; i++) {
        expect(terminal.buffer.lines[i].attached, isTrue, reason: 'line $i');
      }
    });

    test('scrollDown keeps moved lines attached', () {
      final terminal = Terminal();
      terminal.resize(10, 5);

      for (var i = 1; i <= 5; i++) {
        terminal.write('line$i');

        if (i < 5) {
          terminal.write('\r\n');
        }
      }

      terminal.buffer.scrollDown(1);

      expect(terminal.buffer.lines[0].toString(), '');
      expect(terminal.buffer.lines[1].toString(), 'line1');
      expect(terminal.buffer.lines[4].toString(), 'line4');

      for (var i = 0; i < terminal.buffer.lines.length; i++) {
        expect(terminal.buffer.lines[i].attached, isTrue, reason: 'line $i');
      }
    });

    test('scrollUp followed by scrollback insert does not detach moved lines',
        () {
      final terminal = Terminal(maxLines: 30);
      terminal.resize(10, 5);

      for (var i = 0; i < 12; i++) {
        terminal.write('line$i\r\n');
      }

      terminal.buffer.scrollUp(1);

      expect(() => terminal.write('after\r\n'), returnsNormally);

      for (var i = 0; i < terminal.buffer.lines.length; i++) {
        expect(terminal.buffer.lines[i].attached, isTrue, reason: 'line $i');
      }
    });
  });

  group('Buffer.eraseDisplayFromCursor()', () {
    test('works', () {
      final terminal = Terminal();
      terminal.resize(3, 3);
      terminal.write('123\r\n456\r\n789');

      terminal.setCursor(1, 1);
      terminal.buffer.eraseDisplayFromCursor();

      expect(terminal.buffer.lines[0].toString(), '123');
      expect(terminal.buffer.lines[1].toString(), '4');
      expect(terminal.buffer.lines[2].toString(), '');
    });
  });

  group('Buffer.getText() across soft-wrapped lines', () {
    String copy(Terminal terminal, int lastRow) => terminal.buffer.getText(
          BufferRangeLine(CellOffset(0, 0), CellOffset(100, lastRow)),
        );

    for (final entry in {
      'erase line from cursor': '\x1b[1;4H\x1b[K',
      'erase whole line': '\x1b[1;4H\x1b[2K',
      'erase chars up to the end': '\x1b[1;4H\x1b[20X',
    }.entries) {
      test('${entry.key} breaks the wrap into the next line', () {
        final terminal = Terminal()..resize(10, 3);
        terminal.write('abcdefghijklm');
        terminal.write(entry.value);

        expect(terminal.buffer.lines[1].isWrapped, isFalse);
        expect(copy(terminal, 1), endsWith('\nklm'));
      });
    }

    test('erasing short of the end keeps the wrap', () {
      final terminal = Terminal()..resize(10, 3);
      terminal.write('abcdefghijklm\x1b[1;4H\x1b[2X');

      expect(terminal.buffer.lines[1].isWrapped, isTrue);
      expect(copy(terminal, 1), 'abc  fghijklm');
    });

    test('keeps blank cells at the end of a continued line', () {
      final terminal = Terminal()..resize(10, 3);
      // Deleting characters leaves blank cells at the end of the first line
      // while the second one is still its continuation.
      terminal.write('abcdefghijklm\x1b[1;4H\x1b[3P');

      expect(copy(terminal, 1), 'abcghij   klm');
    });

    test('does not pad where a wide character did not fit', () {
      final terminal = Terminal()..resize(5, 3);
      terminal.write('abcd');
      terminal.buffer.lines[1].isWrapped = true;
      terminal.write('\x1b[2;1H好');

      expect(copy(terminal, 1), 'abcd好');
    });
  });
}
