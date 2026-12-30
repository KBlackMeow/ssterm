import 'dart:math' show min;

import 'llm_service.dart';

/// Category of abnormal streaming output caught by [AgentStreamDegenerationGuard].
enum StreamDegenerationKind {
  /// Internal model tool-call / chat-template control tokens leaked into
  /// visible reasoning or text (e.g. DeepSeek DSML, Qwen/GLM/Kimi/MiniMax
  /// special markers).
  protocolLeak,

  /// Model-agnostic periodic repetition / degeneration loop (a chunk of text
  /// or reasoning repeating back-to-back without progress).
  repetitionLoop,
}

/// Snapshot describing why a live model stream was aborted.
class StreamDegenerationDetection {
  const StreamDegenerationDetection({
    required this.kind,
    required this.channel,
    required this.detail,
  });

  final StreamDegenerationKind kind;

  /// Either `'reasoning'` or `'text'`.
  final String channel;

  final String detail;
}

/// Real-time safeguard against model stream degeneration across all providers.
///
/// Monitors `reasoning` and `text` channels independently over a bounded tail
/// window and flags two failure modes:
/// 1. **Protocol token leakage**: internal tool-call / control markup (DeepSeek
///    DSML, Kimi/GLM/Qwen/MiniMax/Llama special tokens) leaking repeatedly into
///    reasoning or text.
/// 2. **Generic repetition loops**: any model getting stuck repeating the same
///    phrase, tag block, or sentence over and over until `max_tokens`.
///
/// Thresholds are intentionally higher for `'text'` than `'reasoning'` and
/// require repeated matches so technical explanations quoting a token once or
/// twice (or ASCII dividers / code indentation) do not false-positive.
class AgentStreamDegenerationGuard {
  static const int _windowSize = 2400;
  static const int _trimThreshold = 4800;
  static const int _repetitionCheckStride = 32;
  static const int _maxPeriod = 300;
  static const int _minPeriod = 3;

  static const _malformedToolNote = '(Note: the tool call above was malformed.)';

  /// Unambiguous internal protocol tokens across major open/reasoning models.
  static final RegExp _highConfidenceProtocolTokens = RegExp(
    r'(?:</?\s*[｜|]DSML[｜|][^>\n]{0,48}>?'
    r'|<[｜|]tool[\u2581_]call(?:s)?[\u2581_](?:begin|end)[｜|]>'
    r'|<[｜|]tool[\u2581_]sep[｜|]>'
    r'|<\|tool_calls_section_(?:begin|end)\|>'
    r'|<\|tool_call_(?:begin|end|argument_begin)\|>'
    r'|</?minimax:tool_call>'
    r'|<\|python_tag\|>'
    r'|<[｜|](?:begin|end)[\u2581_]of[\u2581_]sentence[｜|]>)',
  );

  /// Template/tool tags that may occasionally be quoted in normal prose or
  /// docs, so they require higher repetition counts to trigger.
  static final RegExp _ambiguousProtocolTokens = RegExp(
    r'(?:</?tool_call>'
    r'|<\|im_(?:start|end)\|>'
    r'|<\|eot_id\|>'
    r'|<\|(?:start|end)_header_id\|>'
    r'|<\|observation\|>'
    r'|</?arg_(?:key|value)>)',
  );

  /// Ensures repetitive pure-punctuation dividers (`----`, `====`, `|---|`) or
  /// whitespace runs are never mistaken for a degeneration loop.
  static final RegExp _substantiveChar = RegExp(
    r'[A-Za-z0-9\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]',
  );

  final _ChannelMonitor _reasoning = _ChannelMonitor(
    channel: 'reasoning',
    isReasoning: true,
  );
  final _ChannelMonitor _text = _ChannelMonitor(
    channel: 'text',
    isReasoning: false,
  );

  /// Feeds one stream [event] and returns a [StreamDegenerationDetection] as
  /// soon as abnormal leakage or a repetition loop is detected.
  StreamDegenerationDetection? add(LlmStreamEvent event) {
    if (event.content.isEmpty) return null;
    if (event.kind == 'reasoning') return _reasoning.add(event.content);
    if (event.kind == 'text') return _text.add(event.content);
    return null;
  }

  /// Strips leaked internal tool-call / protocol markup from a stored
  /// `reasoning_content` string before replaying it to a provider (such as
  /// DeepSeek or GLM), preventing a single mildly-corrupted turn from
  /// poisoning subsequent turns while keeping the field present as a String.
  static String sanitizeReasoning(String reasoning) {
    if (reasoning.isEmpty) return reasoning;
    final hasHighConfidence =
        _highConfidenceProtocolTokens.hasMatch(reasoning) ||
        reasoning.contains(_malformedToolNote);
    final hasAmbiguous =
        _ambiguousProtocolTokens.allMatches(reasoning).length >= 2;
    if (!hasHighConfidence && !hasAmbiguous) return reasoning;

    final cleanedLines = <String>[];
    for (final line in reasoning.split('\n')) {
      if (_highConfidenceProtocolTokens.hasMatch(line) ||
          line.contains(_malformedToolNote) ||
          (hasAmbiguous && _ambiguousProtocolTokens.hasMatch(line))) {
        final stripped = line
            .replaceAll(_highConfidenceProtocolTokens, '')
            .replaceAll(_malformedToolNote, '')
            .replaceAll(
              hasAmbiguous ? _ambiguousProtocolTokens : RegExp(r'(?!)'),
              '',
            )
            .trim();
        if (stripped.isNotEmpty) {
          cleanedLines.add(stripped);
        }
      } else {
        cleanedLines.add(line);
      }
    }
    return cleanedLines.join('\n').trim();
  }
}

class _ChannelMonitor {
  _ChannelMonitor({required this.channel, required this.isReasoning});

  final String channel;
  final bool isReasoning;

  String _tail = '';
  int _charsSinceRepetitionCheck = 0;

  StreamDegenerationDetection? add(String chunk) {
    _tail += chunk;
    if (_tail.length > AgentStreamDegenerationGuard._trimThreshold) {
      _tail = _tail.substring(
        _tail.length - AgentStreamDegenerationGuard._windowSize,
      );
    }
    _charsSinceRepetitionCheck += chunk.length;

    final window = _tail.length > AgentStreamDegenerationGuard._windowSize
        ? _tail.substring(
            _tail.length - AgentStreamDegenerationGuard._windowSize,
          )
        : _tail;

    // 1. Check protocol / control-token leakage on chunks that could contain one.
    if (_mightContainProtocolMarker(chunk)) {
      final leak = _detectProtocolLeak(window);
      if (leak != null) return leak;
    }

    // 2. Periodically check for generic suffix repetition loops.
    if (window.length >= 160 &&
        _charsSinceRepetitionCheck >=
            AgentStreamDegenerationGuard._repetitionCheckStride) {
      _charsSinceRepetitionCheck = 0;
      final loop = _detectRepetitionLoop(window);
      if (loop != null) return loop;
    }

    return null;
  }

  static bool _mightContainProtocolMarker(String chunk) {
    for (var i = 0; i < chunk.length; i++) {
      final code = chunk.codeUnitAt(i);
      // '<', '>', '|', '｜' (U+FF5C), ')', 'm' (malformed)
      if (code == 0x3C ||
          code == 0x3E ||
          code == 0x7C ||
          code == 0xFF5C ||
          code == 0x29) {
        return true;
      }
    }
    return false;
  }

  StreamDegenerationDetection? _detectProtocolLeak(String window) {
    final malformedCount = _countOccurrences(
      window,
      AgentStreamDegenerationGuard._malformedToolNote,
    );
    final malformedLimit = isReasoning ? 2 : 3;
    if (malformedCount >= malformedLimit) {
      return StreamDegenerationDetection(
        kind: StreamDegenerationKind.protocolLeak,
        channel: channel,
        detail: 'repeated malformed tool-call marker ($malformedCount×)',
      );
    }

    final highConfidenceCount = AgentStreamDegenerationGuard
        ._highConfidenceProtocolTokens
        .allMatches(window)
        .length;
    final highLimit = isReasoning ? 3 : 4;
    if (highConfidenceCount >= highLimit) {
      return StreamDegenerationDetection(
        kind: StreamDegenerationKind.protocolLeak,
        channel: channel,
        detail: 'leaked internal protocol markup ($highConfidenceCount×)',
      );
    }

    final ambiguousCount = AgentStreamDegenerationGuard._ambiguousProtocolTokens
        .allMatches(window)
        .length;
    final ambiguousLimit = isReasoning ? 4 : 6;
    if (ambiguousCount >= ambiguousLimit) {
      return StreamDegenerationDetection(
        kind: StreamDegenerationKind.protocolLeak,
        channel: channel,
        detail: 'leaked tool/chat template tags ($ambiguousCount×)',
      );
    }

    return null;
  }

  StreamDegenerationDetection? _detectRepetitionLoop(String window) {
    final n = window.length;
    final maxPeriod = min(AgentStreamDegenerationGuard._maxPeriod, n ~/ 4);
    if (maxPeriod < AgentStreamDegenerationGuard._minPeriod) return null;

    final lastCode = window.codeUnitAt(n - 1);

    for (
      var period = AgentStreamDegenerationGuard._minPeriod;
      period <= maxPeriod;
      period++
    ) {
      // O(1) two-point prefilter before scanning backwards.
      if (window.codeUnitAt(n - 1 - period) != lastCode) continue;
      final midOffset = period >> 1;
      if (window.codeUnitAt(n - 1 - midOffset) !=
          window.codeUnitAt(n - 1 - period - midOffset)) {
        continue;
      }

      var matched = 0;
      var i = n - 1;
      while (i - period >= 0 &&
          window.codeUnitAt(i) == window.codeUnitAt(i - period)) {
        matched++;
        i--;
      }

      final copies = (matched ~/ period) + 1;
      final covered = copies * period;
      if (!_exceedsRepetitionThreshold(period, copies, covered)) continue;

      final unit = window.substring(n - period);
      if (!AgentStreamDegenerationGuard._substantiveChar.hasMatch(unit)) {
        continue;
      }

      return StreamDegenerationDetection(
        kind: StreamDegenerationKind.repetitionLoop,
        channel: channel,
        detail: 'repeating $period-char block ($copies×)',
      );
    }

    return null;
  }

  bool _exceedsRepetitionThreshold(int period, int copies, int covered) {
    if (isReasoning) {
      if (period >= 30) return copies >= 5 && covered >= 200;
      if (period >= 12) return copies >= 8 && covered >= 180;
      return copies >= 24 && covered >= 180;
    } else {
      if (period >= 30) return copies >= 6 && covered >= 240;
      if (period >= 12) return copies >= 10 && covered >= 220;
      return copies >= 30 && covered >= 220;
    }
  }

  static int _countOccurrences(String haystack, String needle) {
    var count = 0;
    var index = 0;
    while (true) {
      final found = haystack.indexOf(needle, index);
      if (found < 0) return count;
      count++;
      index = found + needle.length;
    }
  }
}
