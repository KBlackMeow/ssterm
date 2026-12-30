import 'agent_tool_contract.dart';

/// What the runner should do about a tool result that keeps repeating.
enum AgentRepeatVerdict { proceed, warn, stop }

/// Category of semantic exploration stall detected across turns.
enum AgentStallKind {
  consecutiveFailures,
  semanticPingPong,
  noMilestoneProgress,
}

/// Convergence guidance injected when a multi-turn run stops making progress.
class AgentStallSignal {
  const AgentStallSignal({
    required this.kind,
    required this.message,
    this.shouldEscalateReasoning = true,
  });

  final AgentStallKind kind;
  final String message;
  final bool shouldEscalateReasoning;
}

/// Detects a model going in circles:
/// - Consecutive identical calls & normalized results (A -> A -> A: warn at 3, stop at 5).
/// - Two-step oscillation loops (A -> B -> A -> B: warn at 2 full cycles, stop at 3 full cycles).
/// - Semantic stalls across turns (≥5 consecutive error turns, ≥6-turn A/B
///   semantic ping-pong, or ≥10 turns without milestone progress), capped at
///   [maxStallNotices] convergence notices per task with zero triggers on
///   short tasks.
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

  static const maxStallNotices = 2;
  static const consecutiveErrorTurnLimit = 5;
  static const semanticPingPongTurns = 6;
  static const noProgressTurnLimit = 10;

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

  // Semantic stall tracking across turns.
  int _stallNoticesEmitted = 0;
  int _consecutiveErrorTurns = 0;
  int _turnsWithoutProgress = 0;
  final List<String> _semanticTurnActions = <String>[];

  int get stallNoticesEmitted => _stallNoticesEmitted;

  /// Evaluates one completed tool turn for higher-level semantic stalls that
  /// evade exact-signature repetition matching (e.g. tweaking flags while
  /// failing every turn, alternating edit/test without converging, or long
  /// exploration without milestone progress).
  ///
  /// Short tasks never trigger, and at most [maxStallNotices] convergence
  /// reminders are emitted per task.
  AgentStallSignal? recordTurnOutcome({
    required int iteration,
    required List<AgentToolCall> calls,
    required List<AgentToolResult> results,
    bool planUpdated = false,
    bool notesUpdated = false,
  }) {
    final workCalls = calls
        .where((c) => c.name != 'update_plan' && c.name != 'update_notes')
        .toList(growable: false);
    if (workCalls.isEmpty) {
      if (planUpdated || notesUpdated) {
        _turnsWithoutProgress = 0;
      }
      return null;
    }

    final resultById = {for (final r in results) r.toolCallId: r};
    final workResults = [
      for (final c in workCalls)
        if (resultById[c.id] != null) resultById[c.id]!,
    ];

    final allWorkFailed =
        workResults.isNotEmpty && workResults.every((r) => r.isError);
    if (allWorkFailed) {
      _consecutiveErrorTurns++;
    } else if (workResults.any((r) => !r.isError)) {
      _consecutiveErrorTurns = 0;
    }

    final madeMutationProgress = workCalls.any((c) {
      if (c.name != 'write_file' && c.name != 'edit_file') return false;
      final res = resultById[c.id];
      return res != null && !res.isError;
    });
    if (planUpdated || notesUpdated || madeMutationProgress) {
      _turnsWithoutProgress = 0;
    } else {
      _turnsWithoutProgress++;
    }

    final turnAction = workCalls.map(_semanticActionKey).join('+');
    _semanticTurnActions.add(turnAction);
    if (_semanticTurnActions.length > _windowSize) {
      _semanticTurnActions.removeAt(0);
    }

    if (_stallNoticesEmitted >= maxStallNotices) return null;

    if (iteration >= consecutiveErrorTurnLimit &&
        _consecutiveErrorTurns >= consecutiveErrorTurnLimit) {
      final streak = _consecutiveErrorTurns;
      _consecutiveErrorTurns = 0;
      _stallNoticesEmitted++;
      return AgentStallSignal(
        kind: AgentStallKind.consecutiveFailures,
        message:
            '[ssterm convergence notice] Tool calls have failed for $streak '
            'consecutive turns. Pause, read the full error output carefully, '
            're-examine your root-cause hypothesis, and switch to a materially '
            'different strategy or ask the user for missing information.',
      );
    }

    if (iteration >= semanticPingPongTurns && _hasSemanticPingPong()) {
      _semanticTurnActions.clear();
      _stallNoticesEmitted++;
      return const AgentStallSignal(
        kind: AgentStallKind.semanticPingPong,
        message:
            '[ssterm convergence notice] You appear to be oscillating between '
            'the same two actions without converging. Summarize what has been '
            'ruled out, step back, and try a different diagnostic angle instead '
            'of repeating the cycle.',
      );
    }

    if (iteration >= noProgressTurnLimit &&
        _turnsWithoutProgress >= noProgressTurnLimit) {
      final turns = _turnsWithoutProgress;
      _turnsWithoutProgress = 0;
      _stallNoticesEmitted++;
      return AgentStallSignal(
        kind: AgentStallKind.noMilestoneProgress,
        message:
            '[ssterm convergence notice] $turns turns have elapsed without a '
            'recorded milestone or concrete change. Consolidate verified '
            'findings, rule out dead ends, and either execute the next '
            'decisive step or report your findings clearly to the user.',
      );
    }

    return null;
  }

  bool _hasSemanticPingPong() {
    final n = _semanticTurnActions.length;
    if (n < semanticPingPongTurns) return false;
    final a = _semanticTurnActions[n - 2];
    final b = _semanticTurnActions[n - 1];
    if (a == b) return false;
    for (var i = 1; i <= semanticPingPongTurns; i++) {
      final expected = (semanticPingPongTurns - i).isEven ? a : b;
      if (_semanticTurnActions[n - i] != expected) return false;
    }
    return true;
  }

  static String _semanticActionKey(AgentToolCall call) {
    final args = call.arguments;
    final target = switch (call.name) {
      'bash' => _firstCommandWord(args['command']?.toString() ?? ''),
      'read_file' ||
      'write_file' ||
      'edit_file' ||
      'list_dir' ||
      'grep_file' => args['path']?.toString() ?? '',
      'grep_dir' || 'glob_files' => args['path']?.toString() ?? '.',
      'mcp' => '${args['server'] ?? ''}/${args['tool'] ?? ''}',
      _ => '',
    };
    return target.isEmpty ? call.name : '${call.name}:$target';
  }

  static String _firstCommandWord(String command) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return '';
    final match = RegExp(r'^[^\s;|&]+').firstMatch(trimmed);
    return match?.group(0) ?? '';
  }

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
