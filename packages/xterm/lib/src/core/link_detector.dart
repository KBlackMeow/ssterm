import 'dart:math' show min;
import 'dart:typed_data';

import 'package:xterm/src/core/buffer/buffer.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';

/// A web address found in the terminal text.
class TerminalLink {
  const TerminalLink(this.url, this.begin, this.end);

  final String url;

  /// The first cell of the address.
  final CellOffset begin;

  /// The cell after the last one of the address, on the row of the last one.
  final CellOffset end;

  bool contains(CellOffset cell) {
    if (cell.y < begin.y || cell.y > end.y) return false;
    if (cell.y == begin.y && cell.x < begin.x) return false;
    if (cell.y == end.y && cell.x >= end.x) return false;
    return true;
  }

  @override
  String toString() => 'TerminalLink($url, $begin -> $end)';
}

/// The links of a run of soft-wrapped rows.
class TerminalLinkScan {
  const TerminalLinkScan(this.lastRow, this.links);

  /// The last row that was scanned.
  final int lastRow;

  final List<TerminalLink> links;
}

/// Finds http and https addresses in a [Buffer]. It only reads the cells, so
/// the text that is copied from the terminal is never affected.
///
/// An address ends at the first blank or non-ASCII character, which keeps the
/// punctuation of Chinese and other languages out of it. Rows are joined only
/// when the terminal wrapped them itself.
abstract final class TerminalLinkDetector {
  /// How many wrapped rows are followed in each direction, which bounds the
  /// cost of scanning output that has no line breaks.
  static const maxWrappedRows = 64;

  static final _pattern = RegExp(
    r'(?<![A-Za-z0-9+])https?://[^ "<>\\^`{|}]+',
    caseSensitive: false,
  );

  /// Scans the wrapped rows that [row] belongs to. [hyperlinks] maps OSC 8
  /// cell ids to targets, which are reported before text-detected URLs.
  static TerminalLinkScan scan(
    Buffer buffer,
    int row, {
    Map<int, String>? hyperlinks,
  }) {
    final lines = buffer.lines;

    var first = row;
    while (
        first > 0 && row - first < maxWrappedRows && lines[first].isWrapped) {
      first--;
    }

    var last = row;
    while (last + 1 < lines.length &&
        last - row < maxWrappedRows &&
        lines[last + 1].isWrapped) {
      last++;
    }

    final links = <TerminalLink>[];
    if (hyperlinks != null && hyperlinks.isNotEmpty) {
      _scanOscLinks(buffer, first, last, hyperlinks, links);
    }

    if (!_mayContainLink(buffer, first, last)) {
      return TerminalLinkScan(last, links);
    }

    // One character per cell, so that an index in the text is also a position.
    final width = buffer.viewWidth;
    final codes = Uint16List((last - first + 1) * width)
      ..fillRange(0, (last - first + 1) * width, 0x20);
    for (var y = first; y <= last; y++) {
      final line = lines[y];
      final length = min(width, line.length);
      for (var x = 0; x < length; x++) {
        final code = line.getCodePoint(x);
        if (code > 0x20 && code < 0x7f) codes[(y - first) * width + x] = code;
      }
    }
    final text = String.fromCharCodes(codes);

    // True if the scan stopped inside a longer run of wrapped rows.
    final cutStart = first > 0 && lines[first].isWrapped;
    final cutEnd = last + 1 < lines.length && lines[last + 1].isWrapped;

    for (final match in _pattern.allMatches(text)) {
      // Only part of such an address was read.
      if (cutStart && match.start == 0) continue;
      if (cutEnd && match.end == text.length) continue;

      final url = _trim(match.group(0)!);
      if (Uri.tryParse(url)?.host.isEmpty ?? true) continue;

      final lastIndex = match.start + url.length - 1;
      links.add(TerminalLink(
        url,
        CellOffset(match.start % width, first + match.start ~/ width),
        CellOffset(lastIndex % width + 1, first + lastIndex ~/ width),
      ));
    }

    return TerminalLinkScan(last, links);
  }

  static const _hyperlinkShift = 12;
  static const _hyperlinkMask = 0xfff << _hyperlinkShift;

  static void _scanOscLinks(
    Buffer buffer,
    int first,
    int last,
    Map<int, String> hyperlinks,
    List<TerminalLink> links,
  ) {
    final width = buffer.viewWidth;
    final count = (last - first + 1) * width;
    var currentId = 0;
    var runStart = -1;
    for (var index = 0; index < count; index++) {
      final y = first + index ~/ width;
      final x = index % width;
      final line = buffer.lines[y];
      final id = x < line.length
          ? (line.getAttributes(x) & _hyperlinkMask) >> _hyperlinkShift
          : 0;
      if (id == currentId) continue;
      if (currentId != 0 && runStart >= 0) {
        _appendOscLink(
          hyperlinks,
          links,
          currentId,
          width,
          first,
          runStart,
          index - 1,
        );
      }
      currentId = id;
      runStart = id == 0 ? -1 : index;
    }
    if (currentId != 0 && runStart >= 0) {
      _appendOscLink(
        hyperlinks,
        links,
        currentId,
        width,
        first,
        runStart,
        count - 1,
      );
    }
  }

  static void _appendOscLink(
    Map<int, String> hyperlinks,
    List<TerminalLink> links,
    int id,
    int width,
    int first,
    int start,
    int end,
  ) {
    final url = hyperlinks[id];
    if (url == null || url.isEmpty) return;
    links.add(TerminalLink(
      url,
      CellOffset(start % width, first + start ~/ width),
      CellOffset(end % width + 1, first + end ~/ width),
    ));
  }

  /// A cheap check for "://", which most output does not have.
  static bool _mayContainLink(Buffer buffer, int first, int last) {
    // The number of characters of "://" matched so far.
    var matched = 0;
    for (var y = first; y <= last; y++) {
      final line = buffer.lines[y];
      final length = min(buffer.viewWidth, line.length);
      for (var x = 0; x < length; x++) {
        final code = line.getCodePoint(x);
        if (code == 0x2f && matched > 0) {
          if (++matched == 3) return true;
        } else {
          matched = code == 0x3a ? 1 : 0;
        }
      }
    }
    return false;
  }

  /// Drops the punctuation of the surrounding sentence from the end of [url].
  /// A closing bracket is kept if the address also has the opening one.
  static String _trim(String url) {
    var end = url.length;
    while (end > 0) {
      final char = url[end - 1];
      final drop = switch (char) {
        '.' || ',' || ';' || ':' || '!' || '?' || "'" || '*' => true,
        ')' => _isUnopened(url, end, '(', ')'),
        ']' => _isUnopened(url, end, '[', ']'),
        _ => false,
      };
      if (!drop) break;
      end--;
    }
    return url.substring(0, end);
  }

  static bool _isUnopened(String url, int end, String open, String close) {
    var depth = 0;
    for (var i = 0; i < end; i++) {
      if (url[i] == open) depth++;
      if (url[i] == close) depth--;
    }
    return depth < 0;
  }
}
