import 'agent_tool_contract.dart';

/// What the runner should do about a tool result that keeps repeating.
enum AgentRepeatVerdict { proceed, warn, stop }

/// Detects a model going in circles:
/// - Consecutive identical calls & normalized results (A -> A -> A: warn at 3, stop at 5).
/// - Two-step oscillation loops (A -> B -> A -> B: warn at 2 full cycles, stop at 3 full cycles).
///
/// Dynamic output noise (timestamps, UUIDs, artifact ids) is stripped before
/// comparing signatures so real progress resets the streak while stalled loops
/// with ticking clocks are still caught.
class AgentRepeatGuard {
  static const warnAt = 3;
  static const stopAt = 5;
  static const _oscillationWarnCycles = 2;
  static const _oscillationStopCycles = 3;
  static const _windowSize = 12;

  /// The model's prose about a command may be reworded on every attempt, so it
  /// does not make a call different.
  static const _commentary = {'reason', 'risk_level', 'risk_reason'};

  /// Result header lines that differ between otherwise identical executions.
  static final _volatileLines = RegExp(
    r'^\[(tool_call_id=|output_artifact |risk_)[^\n]*$',
    multiLine: true,
  );

  /// Volatile timestamps / UUIDs that change on every retry without progress.
  static final _isoTimestampRe = RegExp(
    r'\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\b',
  );
  static final _uuidRe = RegExp(
    r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
  );

  final List<String> _window = <String>[];
  String? _last;
  int _count = 0;

  AgentRepeatVerdict record(AgentToolCall call, AgentToolResult result) {
    final arguments = [
      for (final key in call.arguments.keys.toList()..sort())
        if (call.name != 'bash' || !_commentary.contains(key))
          '$key=${call.arguments[key]}',
    ];
    final normalizedContent = result.content
        .replaceAll(_volatileLines, '')
        .replaceAll(_isoTimestampRe, '<TS>')
        .replaceAll(_uuidRe, '<UUID>');
    final signature = [
      call.name,
      ...arguments,
      normalizedContent,
    ].join('\u0000');

    _count = signature == _last ? _count + 1 : 1;
    _last = signature;

    _window.add(signature);
    if (_window.length > _windowSize) {
      _window.removeAt(0);
    }

    if (_count >= stopAt) return AgentRepeatVerdict.stop;
    final oscCycles = _trailingTwoStepCycles();
    if (oscCycles >= _oscillationStopCycles) return AgentRepeatVerdict.stop;
    if (_count >= warnAt || oscCycles >= _oscillationWarnCycles) {
      return AgentRepeatVerdict.warn;
    }
    return AgentRepeatVerdict.proceed;
  }

  /// Counts trailing complete `A, B` oscillation pairs where `A != B`.
  int _trailingTwoStepCycles() {
    final n = _window.length;
    if (n < 4) return 0;
    final a = _window[n - 2];
    final b = _window[n - 1];
    if (a == b) return 0;
    var cycles = 1;
    var idx = n - 4;
    while (idx >= 0 && _window[idx] == a && _window[idx + 1] == b) {
      cycles++;
      idx -= 2;
    }
    return cycles;
  }
}
