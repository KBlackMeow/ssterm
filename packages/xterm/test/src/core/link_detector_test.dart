import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

Terminal _terminal(String output, {int columns = 80, int rows = 6}) =>
    Terminal(maxLines: 500)
      ..resize(columns, rows)
      ..write(output);

List<TerminalLink> _links(Terminal terminal, [int row = 0]) =>
    TerminalLinkDetector.scan(terminal.buffer, row).links;

List<String> _urls(String output, {int columns = 80}) => [
      for (final link in _links(_terminal(output, columns: columns))) link.url,
    ];

void main() {
  test('finds http and https addresses and their cells', () {
    final links = _links(_terminal('see https://a.com/x and HTTP://b.org'));

    expect(links.map((l) => l.url), ['https://a.com/x', 'HTTP://b.org']);
    expect(links.first.begin, const CellOffset(4, 0));
    expect(links.first.end, const CellOffset(19, 0));
    expect(links.first.contains(const CellOffset(4, 0)), isTrue);
    expect(links.first.contains(const CellOffset(18, 0)), isTrue);
    expect(links.first.contains(const CellOffset(19, 0)), isFalse);
    expect(links.first.contains(const CellOffset(3, 0)), isFalse);
  });

  test('keeps ports, queries, fragments and IPv6 hosts', () {
    expect(_urls('http://localhost:3000/a?b=1&c=%E4%B8%AD#d'),
        ['http://localhost:3000/a?b=1&c=%E4%B8%AD#d']);
    expect(_urls('http://[::1]:8080/'), ['http://[::1]:8080/']);
  });

  test('ignores other schemes, bare hosts and unfinished addresses', () {
    expect(_urls('file:///etc/hosts ftp://a.com ssh://a.com'), isEmpty);
    expect(_urls('www.example.com localhost:3000'), isEmpty);
    expect(_urls('https:// http://... xhttps://a.com'), isEmpty);
    expect(_urls('12:30 a//b'), isEmpty);
  });

  test('drops the punctuation of the surrounding sentence', () {
    expect(_urls('Go to https://a.com/x.'), ['https://a.com/x']);
    expect(_urls('https://a.com, https://b.com; https://c.com!'),
        ['https://a.com', 'https://b.com', 'https://c.com']);
    expect(_urls("'https://a.com/x', next"), ['https://a.com/x']);
    expect(_urls('"https://a.com/x"'), ['https://a.com/x']);
    expect(_urls('<https://a.com/x>'), ['https://a.com/x']);
    expect(_urls('**https://a.com/x**'), ['https://a.com/x']);
    expect(_urls('|https://a.com/x|'), ['https://a.com/x']);
  });

  test('keeps brackets only when the address opens them', () {
    expect(_urls('(see https://a.com/x)'), ['https://a.com/x']);
    expect(_urls('[docs](https://a.com/x).'), ['https://a.com/x']);
    expect(_urls('https://w.org/wiki/A_(b)'), ['https://w.org/wiki/A_(b)']);
    expect(_urls('(https://w.org/wiki/A_(b))'), ['https://w.org/wiki/A_(b)']);
  });

  test('stops at non-ASCII text', () {
    expect(_urls('详见 https://a.com/x，然后继续'), ['https://a.com/x']);
    expect(_urls('https://a.com是官网'), ['https://a.com']);
    expect(_urls('（https://a.com/x）'), ['https://a.com/x']);

    // Wide characters before a link take two cells each.
    final link = _links(_terminal('中文https://a.com')).single;
    expect(link.begin, const CellOffset(4, 0));
  });

  test('joins an address that the terminal wrapped', () {
    final terminal = _terminal(
      'go https://example.com/a/long/path now',
      columns: 12,
    );

    for (var row = 0; row < 3; row++) {
      final link = _links(terminal, row).single;
      expect(link.url, 'https://example.com/a/long/path');
      expect(link.begin, const CellOffset(3, 0));
      expect(link.end, const CellOffset(10, 2));
    }
    expect(TerminalLinkDetector.scan(terminal.buffer, 0).lastRow, 3);
  });

  test('does not join rows the program broke itself', () {
    final terminal = _terminal('https://a.co\r\nm/path', columns: 12);

    expect(_links(terminal, 0).single.url, 'https://a.co');
    expect(_links(terminal, 1), isEmpty);
  });

  test('never returns part of an address longer than the scan limit', () {
    const columns = 10;
    final url = 'https://a.com/${'x' * columns * 200}';
    final terminal = _terminal(url, columns: columns, rows: 10);

    for (var row = 0; row < terminal.buffer.lines.length; row++) {
      for (final link in _links(terminal, row)) {
        expect(link.url, url);
      }
    }
  });

  test('leaves the cells and the copied text unchanged', () {
    final terminal = _terminal('see https://a.com/x here');
    final cells = List.of(terminal.buffer.lines[0].data);

    expect(_links(terminal), hasLength(1));

    expect(terminal.buffer.lines[0].data, cells);
    expect(
      terminal.buffer.getText(
        BufferRangeLine(const CellOffset(0, 0), const CellOffset(80, 0)),
      ),
      'see https://a.com/x here',
    );
  });

  test('reports OSC 8 hyperlink cell runs', () {
    final terminal = _terminal('alpha beta', columns: 20);
    terminal.setHyperlink(3, 'https://example.com/x');
    final line = terminal.buffer.lines[0];
    for (var x = 0; x < 5; x++) {
      line.setAttributes(x, line.getAttributes(x) | (3 << 12));
    }
    final links = TerminalLinkDetector.scan(
      terminal.buffer,
      0,
      hyperlinks: terminal.hyperlinks,
    ).links;
    expect(links, hasLength(1));
    expect(links.single.url, 'https://example.com/x');
    expect(links.single.begin, const CellOffset(0, 0));
    expect(links.single.end, const CellOffset(5, 0));
    expect(links.single.contains(const CellOffset(4, 0)), isTrue);
    expect(links.single.contains(const CellOffset(5, 0)), isFalse);
  });
}
