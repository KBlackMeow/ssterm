import 'package:test/test.dart';
import 'package:xterm/xterm.dart';

void main() {
  group('BufferLine.getText()', () {
    test('should return the text', () {
      final terminal = Terminal();
      terminal.write('Hello World');
      expect(terminal.buffer.lines[0].getText(), 'Hello World');
    });

    test('getText() should support wide characters', () {
      final text = '😀😁😂🤣😃';
      final terminal = Terminal();
      terminal.write(text);
      expect(terminal.buffer.lines[0].getText(), equals(text));
    });

    test('uses Unicode default presentation for status symbols and emoji', () {
      final terminal = Terminal();
      terminal.write('✉⏺${String.fromCharCode(0x1fae8)}X');

      final line = terminal.buffer.lines[0];
      expect(line.getWidth(0), equals(1)); // bare ✉ is text
      expect(line.getWidth(1), equals(1)); // bare ⏺ is text
      expect(line.getWidth(2), equals(2)); // default emoji
      expect(line.getCodePoint(3), equals(0));
      expect(line.getCodePoint(4), equals('X'.codeUnitAt(0)));
    });

    test('does not retain spinner text beside the ChatCode tool marker', () {
      final terminal = Terminal();
      terminal.write('✢ Burrowing...');
      terminal.write('\r⏺\x1b[1C当前');

      final line = terminal.buffer.lines[0];
      expect(line.getWidth(0), equals(1));
      expect(line.getCodePoint(1), equals(' '.codeUnitAt(0)));
      expect(line.getCodePoint(2), equals('当'.runes.single));
      expect(line.getCodePoint(3), equals(0));
      expect(line.getCodePoint(4), equals('前'.runes.single));
    });

    test('keeps ornamental stars such as U+2722 single-width', () {
      final terminal = Terminal();
      terminal.write('✢X');

      final line = terminal.buffer.lines[0];
      expect(line.getWidth(0), equals(1));
      expect(line.getCodePoint(1), equals('X'.codeUnitAt(0)));
    });

    test('can specify a range', () {
      final terminal = Terminal();
      terminal.write('Hello World');
      expect(terminal.buffer.lines[0].getText(0, 5), 'Hello');
    });

    test('can handle invalid ranges', () {
      final terminal = Terminal();
      terminal.write('Hello World');
      expect(terminal.buffer.lines[0].getText(0, 100), 'Hello World');
    });

    test('can handle negative ranges', () {
      final terminal = Terminal();
      terminal.write('Hello World');
      expect(terminal.buffer.lines[0].getText(-100, 100), 'Hello World');
    });

    test('can handle reversed ranges', () {
      final terminal = Terminal();
      terminal.write('Hello World');
      expect(terminal.buffer.lines[0].getText(5, 0), '');
    });

    test('erase should clear text attributes from blank cells', () {
      final terminal = Terminal();
      terminal.write('\x1b[4mhello');
      terminal.write('\r\x1b[K');

      expect(terminal.buffer.lines[0].getAttributes(0), equals(0));
    });
  });

  group('BufferLine.getText() with cursor-positioned gaps', () {
    test('keeps gaps skipped over by cursor movement as spaces', () {
      final terminal = Terminal();
      // Ink-based TUIs such as Claude Code move the cursor instead of
      // writing spaces.
      terminal.write('\x1b[2Chello\x1b[1Cworld\x1b[20Gend');

      expect(
        terminal.buffer.lines[0].getText(),
        '  hello world      end',
      );
    });

    test('does not pad the unused tail of a line', () {
      final terminal = Terminal();
      terminal.write('hello\x1b[10C\x1b[K');

      expect(terminal.buffer.lines[0].getText(), 'hello');
    });

    test('keeps gaps at the edges of a partial range', () {
      final terminal = Terminal();
      terminal.write('ab\x1b[2Ccd');

      final line = terminal.buffer.lines[0];
      expect(line.getText(0, 4), 'ab  ');
      expect(line.getText(2, 6), '  cd');
    });

    test('does not add spaces for wide character placeholders', () {
      final terminal = Terminal();
      terminal.write('你好\x1b[1C世界');

      final line = terminal.buffer.lines[0];
      expect(line.getText(), '你好 世界');
    });

    test('includes a wide character that the range only half covers', () {
      final terminal = Terminal();
      terminal.write('你好世界');

      final line = terminal.buffer.lines[0];
      expect(line.getText(1, 4), '你好'); // starts on a right half
      expect(line.getText(2, 5), '好世'); // ends on a left half
      expect(line.getText(1, 1), '');
    });

    test('ignores stale cells beyond the line length', () {
      final terminal = Terminal();
      terminal.write('hello\x1b[20Gend');

      final line = terminal.buffer.lines[0];
      line.resize(10);
      expect(line.getText(), 'hello');
    });

    test('copies a multi-line selection with its indentation', () {
      final terminal = Terminal();
      terminal.write('if x:\r\n\x1b[4Creturn\x1b[1Cx');

      expect(
        terminal.buffer.getText(
          BufferRangeLine(CellOffset(0, 0), CellOffset(20, 1)),
        ),
        'if x:\n    return x',
      );
    });
  });

  group('BufferLine.getTrimmedLength()', () {
    test('can get trimmed length', () {
      final line = BufferLine(10);

      final text = 'ABCDEF';

      for (var i = 0; i < text.length; i++) {
        line.setCodePoint(i, text.codeUnitAt(i));
      }

      expect(line.getTrimmedLength(), equals(text.length));
    });

    test('can get trimmed length with wide characters', () {
      final terminal = Terminal();
      final text = '😀😁😂🤣😃';

      terminal.write(text);

      expect(terminal.buffer.lines[0].getTrimmedLength(), equals(text.length));
    });

    test('can handle length larger than the line', () {
      final line = BufferLine(10);

      final text = 'ABCDEF';

      for (var i = 0; i < text.length; i++) {
        line.setCodePoint(i, text.codeUnitAt(i));
      }

      expect(line.getTrimmedLength(1000), equals(text.length));
    });

    test('can handle negative start', () {
      final line = BufferLine(10);

      final text = 'ABCDEF';

      for (var i = 0; i < text.length; i++) {
        line.setCodePoint(i, text.codeUnitAt(i));
      }

      expect(line.getTrimmedLength(-1000), equals(0));
    });
  });

  group('BufferLine.resize', () {
    test('can resize', () {
      final line = BufferLine(10);

      final text = 'ABCDEF';

      for (var i = 0; i < text.length; i++) {
        line.setCodePoint(i, text.codeUnitAt(i));
      }

      line.resize(20);

      expect(line.length, equals(20));
    });
  });

  group('Buffer.createAnchor', () {
    test('works', () {
      final terminal = Terminal();
      final line = terminal.buffer.lines[3];
      final anchor = line.createAnchor(5);

      terminal.insertLines(5);
      expect(anchor.x, 5);
      expect(anchor.y, 8);

      terminal.buffer.clear();
      expect(line.attached, false);
      expect(anchor.attached, false);
    });

    test('line dispose detaches all anchors', () {
      final line = BufferLine(10);
      final anchors = [
        line.createAnchor(1),
        line.createAnchor(3),
        line.createAnchor(5),
      ];

      line.dispose();

      for (final anchor in anchors) {
        expect(anchor.attached, false);
      }
    });
  });
}
