import 'agent_tool_contract.dart';

/// What the runner should do about a tool result that keeps repeating.
enum AgentRepeatVerdict { proceed, warn, stop }

/// Detects a model going in circles: consecutive calls with the same tool,
/// arguments and result. Output that changes, such as progress polling, resets
/// the streak.
class AgentRepeatGuard {
  static const warnAt = 3;
  static const stopAt = 5;

  /// The model's prose about a command may be reworded on every attempt, so it
  /// does not make a call different.
  static const _commentary = {'reason', 'risk_level', 'risk_reason'};

  /// Result header lines that differ between otherwise identical executions.
  static final _volatileLines = RegExp(
    r'^\[(tool_call_id=|output_artifact |risk_)[^\n]*$',
    multiLine: true,
  );

  String? _last;
  int _count = 0;

  AgentRepeatVerdict record(AgentToolCall call, AgentToolResult result) {
    final arguments = [
      for (final key in call.arguments.keys.toList()..sort())
        if (call.name != 'bash' || !_commentary.contains(key))
          '$key=${call.arguments[key]}',
    ];
    final signature = [
      call.name,
      ...arguments,
      result.content.replaceAll(_volatileLines, ''),
    ].join('\u0000');
    _count = signature == _last ? _count + 1 : 1;
    _last = signature;
    if (_count >= stopAt) return AgentRepeatVerdict.stop;
    return _count >= warnAt
        ? AgentRepeatVerdict.warn
        : AgentRepeatVerdict.proceed;
  }
}
