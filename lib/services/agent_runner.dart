import 'dart:async';
import 'dart:io';

import 'agent_context_budget.dart';
import 'agent_conversation_manager.dart';
import 'agent_execution_budget.dart';
import 'agent_model.dart';
import 'agent_repeat_guard.dart';
import 'agent_stream_client_session.dart';
import 'agent_stream_degeneration_guard.dart';
import 'agent_tool_batch.dart';
import 'agent_tool_contract.dart';
import 'agent_tool_registry.dart';
import 'llm_service.dart';

part 'agent_runner_events.dart';

/// A host tool may finish, pause for a later decision, or stop the task.
/// Only the runner appends model messages and pairs tool results.
class AgentToolExecution {
  const AgentToolExecution.completed(AgentToolResult this.result)
    : paused = false,
      stop = false;
  const AgentToolExecution.paused()
    : result = null,
      paused = true,
      stop = false;
  const AgentToolExecution.stopped([this.result]) : paused = false, stop = true;

  final AgentToolResult? result;
  final bool paused;
  final bool stop;
}

enum AgentRunState {
  idle,
  running,
  paused,
  completed,
  cancelled,
  stopped,
  failed,
}

typedef AgentToolExecutor =
    Future<AgentToolExecution> Function(AgentToolCall call, AgentRunner runner);

/// Owns a user task, independent of rendering: model turns, validation,
/// compaction, skill loading, tool-result pairing, pause/resume and cancellation.
/// A runner is single-use; a paused task resumes on the same instance.
class AgentRunner {
  AgentRunner({
    required this.history,
    required this.model,
    required this.registry,
    required this.executeTool,
    required this.contextBudget,
    this.skills = const {},
    this.loadSkill,
    AgentExecutionBudget? budget,
    this.lastPromptTokenCount,
    this.isConcurrentReadOnly,
    this.maxReadOnlyConcurrency = 4,
    Future<void> Function(Duration)? delay,
    DateTime Function()? clock,
    this.log,
  }) : budget = budget ?? AgentExecutionBudget(),
       _clock = clock ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed;

  final AgentConversationHistory history;
  final AgentModel model;
  final AgentToolRegistry Function() registry;
  final AgentToolExecutor executeTool;
  final AgentContextBudget contextBudget;
  final Map<String, String> skills;
  final Future<String?> Function(String id)? loadSkill;
  final AgentExecutionBudget budget;
  final bool Function(AgentToolCall call)? isConcurrentReadOnly;
  final int maxReadOnlyConcurrency;
  final Future<void> Function(Duration) _delay;
  final DateTime Function() _clock;
  final _repeats = AgentRepeatGuard();
  bool _repeatLimitReached = false;
  final void Function(String message)? log;
  final _listeners = <void Function(AgentRunnerEvent)>{};
  final _cancelled = Completer<void>();
  AgentRunState _state = AgentRunState.idle;
  int? lastPromptTokenCount;
  int iteration = 0;
  List<AgentToolCall> _calls = const [];
  final _results = <AgentToolResult>[];
  AgentToolCall? _pending;
  int _nextCallIndex = 0;
  bool _modelClosed = false;

  AgentRunState get state => _state;
  bool get isCancelled => _state == AgentRunState.cancelled;
  AgentToolCall? get pendingTool => _pending;

  void Function() subscribe(void Function(AgentRunnerEvent) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void _emit(AgentRunnerEvent event) {
    for (final listener in List.of(_listeners)) {
      listener(event);
    }
  }

  Future<void> run() {
    if (_state != AgentRunState.idle) throw StateError('Task already started.');
    return _drive();
  }

  /// A rejection stops the task; an approved or failed operation may resume
  /// the remaining independent calls without another model request.
  Future<void> resume(AgentToolResult result, {bool stop = false}) {
    if (_state != AgentRunState.paused || result.toolCallId != _pending?.id) {
      throw StateError('Result must answer the paused tool call.');
    }
    budget.resumeClock(_clock());
    _results.add(_guardRepeat(_pending!, result));
    _pending = null;
    return _drive(resumed: result, stopAfterResume: stop);
  }

  /// Invalidates pending work immediately, including a non-cooperative tool or
  /// summary request. Late results can never modify this task's transcript.
  void cancel() {
    if (_state != AgentRunState.idle &&
        _state != AgentRunState.running &&
        _state != AgentRunState.paused) {
      return;
    }
    final wasPaused = _state == AgentRunState.paused;
    _state = AgentRunState.cancelled;
    _pending = null;
    _flushResults(missingReason: 'interrupted by user');
    _cancelled.complete();
    _closeModel();
    if (wasPaused) _emit(AgentRunEnded(_state));
  }

  /// Awaits a decision a tool is blocked on without charging the wait to the
  /// elapsed budget. Paused tool calls are excluded automatically.
  Future<T> waitForUser<T>(Future<T> decision) async {
    budget.pauseClock(_clock());
    try {
      return await decision;
    } finally {
      budget.resumeClock(_clock());
    }
  }

  Future<T> _active<T>(Future<T> operation) => Future.any([
    operation,
    _cancelled.future.then<T>((_) => throw const _RunCancelled()),
  ]);

  Future<void> _drive({
    AgentToolResult? resumed,
    bool stopAfterResume = false,
  }) async {
    _state = AgentRunState.running;
    _emit(const AgentRunStarted());
    try {
      if (resumed != null && !isCancelled) {
        _emit(AgentToolCompleted(resumed));
        if (!isCancelled && stopAfterResume) {
          _state = AgentRunState.stopped;
          _flushResults(missingReason: 'user rejected the pending operation');
        } else if (!isCancelled && _repeatLimitReached) {
          _stopForRepeat();
        } else if (!isCancelled) {
          await _executeBatch();
        }
      }
      while (_state == AgentRunState.running) {
        iteration++;
        await _compact();
        if (isCancelled) break;
        if (contextBudget.isHardLimitExceeded(
          estimatedTokens: AgentContextBudget.estimateHistoryTokens(history),
          exactUsageTokens: lastPromptTokenCount,
        )) {
          _stop(
            '[Agent run stopped] Context remains above the safe model limit after compaction.',
          );
          break;
        }
        final stop = budget.consumeModelRequest(_clock());
        if (stop != null) {
          _stopForBudget(stop);
          break;
        }
        _emit(const AgentResponseStarted());
        if (isCancelled) break;
        final reply = await _readResponse();
        if (isCancelled) break;
        lastPromptTokenCount = reply.promptTokenCount;
        final text = LlmService.stripForgedCommandFeedback(reply.text);
        final error = LlmService.incompleteStreamError(
          text: text,
          hasReasoning: reply.reasoning.isNotEmpty,
          toolCallCount: reply.toolCalls.length,
          finishReason: reply.finishReason,
          malformedEventCount: reply.malformedEventCount,
        );
        if (error != null) throw StateError(error);
        if (reply.toolCalls.isEmpty &&
            LlmService.isRawWebSearchEnvelope(text)) {
          history.add(
            AgentConversationItem.text(role: 'assistant', content: text),
          );
          history.add(
            AgentConversationItem.text(
              role: 'user',
              content:
                  'You echoed the raw web-search results instead of answering. '
                  'Use the search results already provided to answer the user directly now. '
                  'Do not repeat the envelope or call web_search again.',
            ),
          );
          _emit(const AgentResponseDiscarded());
          _emit(
            const AgentStatusChanged(
              'Search results received; preparing answer…',
            ),
          );
          continue;
        }
        final activeRegistry = registry();
        _calls = [
          for (final call in reply.toolCalls)
            activeRegistry.normalizeToolCall(call),
        ];
        _results.clear();
        history.add(
          _calls.isEmpty
              ? AgentConversationItem.text(role: 'assistant', content: text)
              : AgentConversationItem.assistantToolCalls(
                  _calls,
                  content: text.isEmpty ? null : text,
                  reasoningContent: reply.reasoning.isEmpty
                      ? null
                      : AgentStreamDegenerationGuard.sanitizeReasoning(
                          reply.reasoning,
                        ),
                  thinkingBlocks: reply.thinkingBlocks,
                ),
        );
        _emit(
          AgentResponseCompleted(
            reply,
            LlmService.stripCompletionMarkers(text),
          ),
        );
        log?.call(
          'iter=$iteration reply history=${history.length} '
          'chars=${text.length} tools=${_calls.length} '
          'prompt_tokens=${reply.promptTokenCount ?? -1} '
          'completion_tokens=${reply.completionTokenCount ?? -1}',
        );
        if (isCancelled) break;
        if (_calls.isEmpty) {
          _state = AgentRunState.completed;
          break;
        }
        final rejection = AgentToolBatch.rejectionReason(
          _calls,
          activeRegistry,
          finishReason: reply.finishReason,
        );
        if (rejection != null) {
          _results.addAll(
            _calls.map(
              (call) => _guardRepeat(
                call,
                AgentToolResult(
                  toolCallId: call.id,
                  content: '[Tool call was not executed] $rejection',
                  isError: true,
                ),
              ),
            ),
          );
          _emit(AgentNotice(rejection));
          if (_repeatLimitReached) {
            _stopForRepeat();
          } else {
            _flushResults();
          }
          continue;
        }
        await _executeBatch();
      }
    } on _RunCancelled {
      // cancel() has already finalized the transcript and closed transport.
    } catch (error, stack) {
      if (!isCancelled) {
        _flushResults(missingReason: 'agent failed before execution completed');
        _state = AgentRunState.failed;
        log?.call('error scope=loop type=${error.runtimeType} $stack');
        _emit(AgentRunFailed(AgentStreamLogSanitizer.message(error)));
      }
    } finally {
      if (_state != AgentRunState.paused) _closeModel();
      _emit(AgentRunEnded(_state));
    }
  }

  /// The cursor and accumulated results survive any number of approval pauses.
  /// Contiguous read-only calls run concurrently (bounded by
  /// [maxReadOnlyConcurrency]) when [isConcurrentReadOnly] is supplied, while
  /// preserving exact provider order in recorded results. Mutating, stateful,
  /// or approval-gated calls form strict sequential barriers.
  Future<void> _executeBatch() async {
    while (_state == AgentRunState.running && _nextCallIndex < _calls.length) {
      final canParallelize =
          isConcurrentReadOnly != null && maxReadOnlyConcurrency > 1;
      if (canParallelize && _canRunConcurrently(_calls[_nextCallIndex])) {
        final wave = <AgentToolCall>[];
        while (_nextCallIndex < _calls.length &&
            wave.length < maxReadOnlyConcurrency &&
            _canRunConcurrently(_calls[_nextCallIndex])) {
          final candidate = _calls[_nextCallIndex];
          if (candidate.name == 'bash') {
            final stop = budget.consumeShellCall(_clock());
            if (stop != null) {
              if (wave.isEmpty) {
                _flushResults(missingReason: 'execution budget reached');
                _stopForBudget(stop);
              }
              break;
            }
          }
          _nextCallIndex++;
          wave.add(candidate);
        }
        if (wave.isEmpty) break;
        if (wave.length > 1) {
          await _executeConcurrentWave(wave);
          continue;
        }
        // Single read-only call: fall through with already-consumed budget.
        await _executeSingleCall(wave.single, shellBudgetAlreadyConsumed: true);
        continue;
      }

      final call = _calls[_nextCallIndex++];
      await _executeSingleCall(call, shellBudgetAlreadyConsumed: false);
    }
    if (_state == AgentRunState.paused) return;
    _flushResults();
    if (_state == AgentRunState.running) {
      _emit(const AgentStatusChanged('Feedback sent, AI thinking…'));
    }
  }

  bool _canRunConcurrently(AgentToolCall call) {
    if (call.name == 'use_skill' || call.name == 'update_plan') return false;
    return isConcurrentReadOnly?.call(call) == true;
  }

  Future<void> _executeConcurrentWave(List<AgentToolCall> wave) async {
    for (final call in wave) {
      _emit(AgentToolStarted(call));
      if (isCancelled) return;
      toolCallCount++;
    }
    final executions = await _active(
      Future.wait<AgentToolExecution>([
        for (final call in wave) _runToolSafe(call),
      ]),
    );
    if (isCancelled) return;
    for (var i = 0; i < wave.length; i++) {
      final call = wave[i];
      final execution = executions[i];
      final result = execution.result;
      if (result != null) {
        if (result.toolCallId != call.id) {
          throw StateError('Mismatched tool result id.');
        }
        final guarded = _guardRepeat(call, result);
        _results.add(guarded);
        _emit(AgentToolCompleted(guarded));
      }
      if (execution.stop) {
        _state = AgentRunState.stopped;
        break;
      }
      if (_repeatLimitReached) {
        _stopForRepeat();
        break;
      }
    }
  }

  Future<AgentToolExecution> _runToolSafe(AgentToolCall call) async {
    try {
      return await executeTool(call, this);
    } on _RunCancelled {
      rethrow;
    } catch (error) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: '[Tool failed] ${AgentStreamLogSanitizer.message(error)}',
          isError: true,
        ),
      );
    }
  }

  Future<void> _executeSingleCall(
    AgentToolCall call, {
    required bool shellBudgetAlreadyConsumed,
  }) async {
    if (!shellBudgetAlreadyConsumed && call.name == 'bash') {
      final stop = budget.consumeShellCall(_clock());
      if (stop != null) {
        _flushResults(missingReason: 'execution budget reached');
        _stopForBudget(stop);
        return;
      }
    }
    _emit(AgentToolStarted(call));
    if (isCancelled) return;
    AgentToolExecution execution;
    try {
      toolCallCount++;
      execution = switch (call.name) {
        'use_skill' => await _active(_loadSkill(call)),
        'update_plan' => _updatePlan(call),
        _ => await _active(executeTool(call, this)),
      };
    } on _RunCancelled {
      rethrow;
    } catch (error) {
      execution = AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: '[Tool failed] ${AgentStreamLogSanitizer.message(error)}',
          isError: true,
        ),
      );
    }
    if (isCancelled) return;
    if (execution.paused) {
      _pending = call;
      _state = AgentRunState.paused;
      budget.pauseClock(_clock());
      return;
    }
    final result = execution.result;
    if (result != null) {
      if (result.toolCallId != call.id) {
        throw StateError('Mismatched tool result id.');
      }
      // The plan tool neither counts toward nor breaks a repeat streak.
      final guarded = call.name == 'update_plan'
          ? result
          : _guardRepeat(call, result);
      _results.add(guarded);
      _emit(AgentToolCompleted(guarded));
    }
    if (isCancelled) return;
    if (execution.stop) {
      _state = AgentRunState.stopped;
      return;
    }
    if (_repeatLimitReached) {
      _stopForRepeat();
    }
  }

  void _closeModel() {
    if (_modelClosed) return;
    _modelClosed = true;
    model.close();
  }

  /// Tool calls started in this run. The host uses it to advertise
  /// `update_plan` only once a task has proven to be multi-step.
  int toolCallCount = 0;

  /// The model's latest checklist; replaced wholesale by each `update_plan`.
  List<AgentPlanStep> plan = const [];

  static const planAfterToolCalls = 3;

  AgentToolExecution _updatePlan(AgentToolCall call) {
    final raw = call.arguments['steps'];
    final steps = <AgentPlanStep>[
      if (raw is List)
        for (final item in raw)
          if (item is Map && item['step'] is String && item['status'] is String)
            AgentPlanStep(item['step'] as String, item['status'] as String),
    ];
    final inProgress = steps.where((s) => s.status == 'in_progress').length;
    if (steps.isEmpty || inProgress > 1) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: steps.isEmpty
              ? '[Plan rejected] steps must be a non-empty list.'
              : '[Plan rejected] at most one step may be in_progress.',
          isError: true,
        ),
      );
    }
    plan = List.unmodifiable(steps);
    _emit(AgentPlanUpdated(plan));
    return AgentToolExecution.completed(
      AgentToolResult(toolCallId: call.id, content: '[Plan updated]'),
    );
  }

  Future<AgentToolExecution> _loadSkill(AgentToolCall call) async {
    final id = call.arguments['skill_id'] as String;
    final body = skills.containsKey(id) && loadSkill != null
        ? await loadSkill!(id)
        : null;
    if (isCancelled) throw const _RunCancelled();
    final content = body == null
        ? '[Skill not found: $id]\n\nAvailable ids: ${skills.keys.join(', ')}. '
              'Proceed without a skill — DO NOT retry the same use_skill tool call.'
        : '[Skill loaded: $id]\n\n$body';
    _emit(AgentSkillLoaded(id, skills[id] ?? '', body != null));
    return AgentToolExecution.completed(
      AgentToolResult(
        toolCallId: call.id,
        content: content,
        isError: body == null,
      ),
    );
  }

  void _flushResults({String missingReason = 'task stopped before execution'}) {
    if (_calls.isEmpty) return;
    history.add(
      AgentConversationItem.toolResults(
        AgentToolBatch.completeResults(
          _calls,
          _results,
          missingReason: missingReason,
        ),
      ),
    );
    _calls = const [];
    _results.clear();
    _nextCallIndex = 0;
  }

  void _stopForBudget(AgentBudgetStop stop) {
    final reason = switch (stop.limit) {
      AgentBudgetLimit.modelRequests => 'model request limit reached',
      AgentBudgetLimit.shellCalls => 'shell command limit reached',
      AgentBudgetLimit.elapsed => 'time limit reached',
    };
    _stopResumable(reason);
  }

  AgentToolResult _guardRepeat(AgentToolCall call, AgentToolResult result) {
    final verdict = _repeats.record(call, result);
    if (verdict == AgentRepeatVerdict.stop) _repeatLimitReached = true;
    if (verdict != AgentRepeatVerdict.warn) return result;
    return AgentToolResult(
      toolCallId: result.toolCallId,
      content:
          '${result.content}\n\n[ssterm notice] This identical call has returned '
          'the identical result several times in a row. Try a different '
          'approach, or explain what is blocking you.',
      isError: result.isError,
      images: result.images,
    );
  }

  void _stopForRepeat() {
    _flushResults(missingReason: 'repeated identical tool calls');
    _stopResumable(
      'the same tool call returned the same result '
      '${AgentRepeatGuard.stopAt} times in a row',
    );
  }

  void _stopResumable(String reason) => _stop(
    '[Agent run stopped] $reason. '
    'Click Continue or send a follow-up message such as "continue" to resume '
    'with a fresh budget.',
    canContinue: true,
  );

  void _stop(String text, {bool canContinue = false}) {
    _state = AgentRunState.stopped;
    history.add(AgentConversationItem.text(role: 'assistant', content: text));
    _emit(AgentNotice(text, canContinue: canContinue));
  }

  Future<void> _compact({bool force = false}) async {
    final planSteps = [
      for (final step in plan) '[${step.status}] ${step.step}',
    ];
    final outcome = await _active(
      const AgentConversationManager().compactIfNeeded(
        history: history,
        budget: contextBudget,
        lastPromptTokenCount: lastPromptTokenCount,
        planSteps: planSteps,
        force: force,
        isCurrent: () => !isCancelled,
        onStart: () => _emit(const AgentStatusChanged('Compressing context…')),
        summarize: (prompt) =>
            isCancelled ? Future<String?>.value(null) : model.summarize(prompt),
      ),
    );
    if (isCancelled) return;
    _emit(const AgentStatusChanged(null));
    if (outcome == AgentCompactionOutcome.summarized ||
        outcome == AgentCompactionOutcome.trimmed) {
      lastPromptTokenCount = null;
      log?.call('context_compaction result=${outcome.name}');
    }
  }

  static const _maxDegenerationRetries = 2;

  void _sanitizeHistoryReasoning() {
    for (var i = 0; i < history.length; i++) {
      final item = history[i];
      final raw = item.reasoningContent;
      if (raw == null || item.toolCalls.isEmpty) continue;
      final cleaned = AgentStreamDegenerationGuard.sanitizeReasoning(raw);
      if (cleaned != raw) {
        history[i] = AgentConversationItem.assistantToolCalls(
          item.toolCalls,
          content: item.content,
          reasoningContent: cleaned,
          thinkingBlocks: item.thinkingBlocks,
        );
      }
    }
  }

  Future<AgentModelReply> _readResponse() async {
    var recoveredContext = false;
    var degenerationRetries = 0;
    const maxAttempts = AgentStreamRetryPolicy.maxRateLimitRetries + 1;
    var attempt = 1;
    while (attempt <= maxAttempts) {
      if (isCancelled) throw const _RunCancelled();
      var reply = const AgentModelReply();
      final degenerationGuard = AgentStreamDegenerationGuard();
      try {
        await _active(() async {
          await for (final event in model.stream(List.unmodifiable(history))) {
            if (isCancelled) throw const _RunCancelled();
            final detection = degenerationGuard.add(event);
            if (detection != null) {
              throw _StreamDegenerated(detection);
            }
            reply = reply.add(event);
            _emit(AgentResponseUpdated(reply));
          }
        }());
        if (degenerationRetries > 0) {
          _emit(const AgentStatusChanged(null));
        }
        return reply;
      } on _RunCancelled {
        rethrow;
      } on _StreamDegenerated catch (degenerated) {
        if (isCancelled) throw const _RunCancelled();
        model.reset();
        degenerationRetries++;
        _emit(const AgentResponseDiscarded());
        _sanitizeHistoryReasoning();
        final detection = degenerated.detection;
        log?.call(
          'stream_degeneration channel=${detection.channel} '
          'kind=${detection.kind.name} detail="${detection.detail}" '
          'retry=$degenerationRetries/$_maxDegenerationRetries',
        );
        if (degenerationRetries > _maxDegenerationRetries) {
          _emit(const AgentStatusChanged(null));
          final reason = detection.kind == StreamDegenerationKind.protocolLeak
              ? 'leaked internal protocol markup'
              : 'entered a repetition loop';
          throw StateError(
            'Model output $reason in ${detection.channel} '
            '(${detection.detail}) and did not recover after '
            '$_maxDegenerationRetries retries. Try starting a new session, '
            'compressing context, or disabling thinking mode.',
          );
        }
        _emit(
          AgentStatusChanged(
            'Detected abnormal model output loop. '
            'Retrying ($degenerationRetries/$_maxDegenerationRetries)…',
          ),
        );
        await _active(_delay(const Duration(milliseconds: 500)));
        if (isCancelled) throw const _RunCancelled();
        _emit(const AgentResponseStarted());
        _emit(const AgentStatusChanged('Retrying request…'));
        continue;
      } catch (error) {
        if (isCancelled) throw const _RunCancelled();
        final empty =
            reply.text.isEmpty &&
            reply.reasoning.isEmpty &&
            reply.toolCalls.isEmpty;
        final message = AgentStreamLogSanitizer.message(error).toLowerCase();
        if (empty &&
            !recoveredContext &&
            (message.contains('context length') ||
                message.contains('context_length') ||
                message.contains('maximum context') ||
                message.contains('too many tokens'))) {
          recoveredContext = true;
          await _compact(force: true);
          if (isCancelled) throw const _RunCancelled();
          model.reset();
          attempt++;
          continue;
        }
        final rateLimited =
            error is LlmHttpException && error.statusCode == 429 ||
            RegExp(
              r'\bhttp\s*429\b|\bstatus(?:\s+code)?[=: ]+429\b',
            ).hasMatch(message) ||
            message.contains('rate limit') ||
            message.contains('too many requests') ||
            message.contains('resource_exhausted');
        final serverError =
            error is LlmHttpException &&
                const {500, 502, 503, 504, 529}.contains(error.statusCode) ||
            RegExp(
              r'\bhttp\s*(?:500|502|503|504|529)\b',
            ).hasMatch(message) ||
            message.contains('overloaded') ||
            message.contains('service unavailable') ||
            message.contains('bad gateway') ||
            message.contains('gateway timeout');
        final transient =
            error is HttpException ||
            error is SocketException ||
            error is TimeoutException ||
            message.contains('handshakeexception') ||
            message.contains('tlsexception') ||
            message.contains('connection closed') ||
            message.contains('timed out');
        final retryAfter = error is LlmHttpException ? error.retryAfter : null;
        final delay = AgentStreamRetryPolicy.delayAfterAttempt(
          attempt,
          isRateLimited: rateLimited,
          isServerError: serverError,
          retryAfter: retryAfter,
        );
        if (!AgentStreamRetryPolicy.canRetry(
              attempt: attempt,
              hasText: reply.text.isNotEmpty,
              hasReasoning: reply.reasoning.isNotEmpty,
              hasToolCalls: reply.toolCalls.isNotEmpty,
              isActive: !isCancelled,
              isTransient: transient,
              isRateLimited: rateLimited,
              isServerError: serverError,
              retryAfter: retryAfter,
            ) ||
            delay == null) {
          rethrow;
        }
        model.reset();
        log?.call(
          'stream_retry attempt=$attempt/$maxAttempts backoff_ms=${delay.inMilliseconds} '
          'msg=${AgentStreamLogSanitizer.message(error)}',
        );
        final waitSeconds = (delay.inMilliseconds / 1000).ceil().clamp(1, 60);
        if (rateLimited) {
          _emit(
            AgentStatusChanged(
              'Rate limited. Retrying in ${waitSeconds}s…',
            ),
          );
        } else if (serverError) {
          _emit(
            AgentStatusChanged(
              'Provider temporarily unavailable. Retrying in ${waitSeconds}s…',
            ),
          );
        }
        await _active(_delay(delay));
        if (rateLimited || serverError) {
          _emit(const AgentStatusChanged('Retrying request…'));
        }
        attempt++;
      }
    }
    throw StateError('Model retry attempts exhausted.');
  }
}

class _RunCancelled implements Exception {
  const _RunCancelled();
}

class _StreamDegenerated implements Exception {
  const _StreamDegenerated(this.detection);
  final StreamDegenerationDetection detection;
}
