import 'dart:convert';
import 'dart:math';

import 'file_write_service.dart';

/// Bounded literal search in one file on the active local or SSH adapter.
class AgentFileSearch {
  AgentFileSearch._();

  static Future<String> search({
    required FileSystemAdapter adapter,
    required String path,
    required String pattern,
    bool ignoreCase = false,
    bool regex = false,
    int startOffset = 0,
    int maxMatches = 50,
  }) async {
    if (pattern.isEmpty) throw ArgumentError('Search pattern is empty.');
    if (startOffset < 0) throw ArgumentError('startOffset must be non-negative.');
    if (maxMatches < 1 || maxMatches > 100) {
      throw ArgumentError('maxMatches must be between 1 and 100.');
    }
    const maxScannedBytes = 1024 * 1024;
    const maxResultBytes = 8 * 1024;
    final compiledRe = regex
        ? RegExp(pattern, caseSensitive: !ignoreCase)
        : null;
    final needle = ignoreCase ? pattern.toLowerCase() : pattern;
    final matches = <String>[];
    final line = <int>[];
    var offset = startOffset;
    final scanLimit = startOffset + maxScannedBytes;
    var lineNumber = 1;
    var resultBytes = 0;
    var totalBytes = 0;
    var hitLimit = false;
    var lineOverflow = false;
    var skippedLongLine = false;
    await adapter.withSequentialReader(path, (read) async {
      while (offset < scanLimit) {
        final chunk = await read(offset, 32768);
        totalBytes = chunk.totalBytes;
        if (chunk.bytes.isEmpty) break;
        for (final byte in chunk.bytes) {
          if (byte == 10) {
            if (!lineOverflow) {
              final text = utf8.decode(line, allowMalformed: true);
              final match = _findMatch(
                text,
                needle: needle,
                ignoreCase: ignoreCase,
                compiledRe: compiledRe,
              );
              if (match != null) {
                final rendered = _renderMatch(
                  lineNumber,
                  text,
                  match.start,
                  match.length,
                );
                final size = utf8.encode(rendered).length;
                if (matches.length >= maxMatches ||
                    resultBytes + size > maxResultBytes) {
                  hitLimit = true;
                  break;
                }
                matches.add(rendered);
                resultBytes += size;
              }
            }
            line.clear();
            lineOverflow = false;
            lineNumber++;
          } else if (!lineOverflow) {
            if (line.length < 8192) {
              line.add(byte);
            } else {
              lineOverflow = true;
              skippedLongLine = true;
              line.clear();
            }
          }
        }
        offset = chunk.nextOffset;
        if (hitLimit || !chunk.hasMore) break;
      }
    });
    if (!hitLimit && offset >= totalBytes && line.isNotEmpty && !lineOverflow) {
      final text = utf8.decode(line, allowMalformed: true);
      final match = _findMatch(
        text,
        needle: needle,
        ignoreCase: ignoreCase,
        compiledRe: compiledRe,
      );
      if (match != null) {
        final rendered = _renderMatch(
          lineNumber,
          text,
          match.start,
          match.length,
        );
        if (matches.length < maxMatches &&
            resultBytes + utf8.encode(rendered).length <= maxResultBytes) {
          matches.add(rendered);
        } else {
          hitLimit = true;
        }
      }
    }
    final status = hitLimit
        ? 'Match/output limit reached (scanned to offset $offset of $totalBytes).'
        : offset < totalBytes
        ? (startOffset == 0
              ? 'Scanned first $offset of $totalBytes bytes; continue with offset=$offset or narrow the search.'
              : 'Scanned bytes $startOffset-$offset of $totalBytes; continue with offset=$offset or narrow the search.')
        : 'Scanned $totalBytes bytes.';
    return '[Search $path: ${matches.length} match(es)]\n'
        '${matches.isEmpty ? '(none)' : matches.join('\n')}\n$status'
        '${skippedLongLine ? ' Lines longer than 8192 bytes were skipped.' : ''}';
  }

  static ({int start, int length})? _findMatch(
    String text, {
    required String needle,
    required bool ignoreCase,
    required RegExp? compiledRe,
  }) {
    if (compiledRe != null) {
      final m = compiledRe.firstMatch(text);
      if (m == null) return null;
      return (start: m.start, length: m.end - m.start);
    }
    final haystack = ignoreCase ? text.toLowerCase() : text;
    final idx = haystack.indexOf(needle);
    if (idx < 0) return null;
    return (start: idx, length: needle.length);
  }

  static String _renderMatch(
    int lineNumber,
    String text,
    int matchIndex,
    int matchLength,
  ) {
    if (text.length <= 500) return '$lineNumber: $text';
    var start = max(0, matchIndex - 100);
    var end = min(text.length, start + 500);
    if (matchIndex + matchLength > end) {
      end = min(text.length, matchIndex + matchLength);
      start = max(0, end - 500);
    }
    if (start > 0 && _isLowSurrogate(text.codeUnitAt(start))) start--;
    if (end < text.length && _isHighSurrogate(text.codeUnitAt(end - 1))) {
      end++;
    }
    return '$lineNumber: ${start > 0 ? '…' : ''}'
        '${text.substring(start, end)}${end < text.length ? '…' : ''}';
  }

  static bool _isLowSurrogate(int value) => value >= 0xDC00 && value <= 0xDFFF;
  static bool _isHighSurrogate(int value) => value >= 0xD800 && value <= 0xDBFF;
}
