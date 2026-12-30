import 'dart:async';
import 'dart:collection';

import '../models/agent_config.dart';
import 'agent_context_budget.dart';
import 'agent_execution_budget.dart';
import 'agent_model.dart';
import 'agent_output_store.dart';
import 'agent_read_tools.dart';
import 'agent_runner.dart';
import 'agent_session_read_tools.dart';
import 'agent_session_registry.dart';
import 'agent_stream_client_session.dart';
import 'agent_tool_contract.dart';
import 'agent_tool_registry.dart';
import 'command_readonly.dart';
import 'command_risk.dart';
import 'command_safety.dart';
import 'file_write_service.dart';
import 'llm_service.dart';
import 'secret_redactor.dart';

/// Bounded async semaphore used to cap concurrent subagent I/O (especially
/// important over SSH where `sshd MaxSessions` typically defaults to 10).
class AgentConcurrencyLimiter {
  AgentConcurrencyLimiter(this.maxConcurrent) : assert(maxConcurrent > 0);

  final int maxConcurrent;
  int _active = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  Future<T> run<T>(Future<T> Function() action) async {
    if (_active >= maxConcurrent) {
      final gate = Completer<void>();
      _waiters.add(gate);
      await gate.future;
    }
    _active++;
    try {
      return await action();
    } finally {
      _active--;
      if (_waiters.isNotEmpty) {
        _waiters.removeFirst().complete();
      }
    }
  }
}

typedef ExploreReadOnlyCommandRunner =
    Future<({String output, int? exitCode})?> Function(
      String command, {
      required bool Function() isCancelled,
    });

typedef ExploreModelFactory = AgentModel Function(String systemPrompt);

/// Isolated read-only subagent for multi-directory / multi-file investigation.
///
/// Runs a separate [AgentRunner] with a clean [AgentConversationHistory] and a
/// strictly read-only tool allow-list so large raw file/log reads stay inside
/// the subagent and only a compact structured evidence report returns to the
/// parent conversation.
class AgentExploreSubagent {
  AgentExploreSubagent({
    required this.modelFactory,
    required this.outputStore,
    this.fileSystem,
    this.sessionRegistry,
    this.currentSessionId,
    this.runReadOnlyShell,
    this.dangerousPolicy,
    this.dlpRedactionEnabled = true,
    this.contextWindowTokens,
    this.maxModelRequests = defaultMaxModelRequests,
    this.maxShellCalls = defaultMaxShellCalls,
    this.maxElapsed = defaultMaxElapsed,
    this.maxReturnChars = defaultMaxReturnChars,
    AgentConcurrencyLimiter? ioLimiter,
  }) : _ioLimiter = ioLimiter ?? AgentConcurrencyLimiter(3);

  static const int defaultMaxModelRequests = 8;
  static const int defaultMaxShellCalls = 6;
  static const Duration defaultMaxElapsed = Duration(seconds: 60);
  static const int defaultMaxReturnChars = 6000;

  /// Strict read-only tool set exposed to the explore subagent. Mutating,
  /// approval-gated, interactive, and recursive tools are permanently excluded.
  static const Set<String> allowedToolNames = {
    'read_file',
    'grep_file',
    'list_dir',
    'glob_files',
    'grep_dir',
    'read_output',
    'grep_output',
    'list_sessions',
    'search_sessions',
    'read_session',
    'bash',
  };

  static const String systemPrompt = '''
<role>
You are an isolated read-only exploration subagent for SSTerm.
Your job is to inspect files, logs, configs, or command outputs using ONLY read-only tools and return a concise, structured evidence report for the main agent.
</role>

<rules>
- NEVER attempt to modify files, run mutating commands, or ask the user questions.
- Keep investigation focused and bounded. Stop as soon as you have verified evidence answering the assigned task.
- Return a compact structured report with:
  1. Direct answer / key findings
  2. Supporting evidence (exact file paths, line numbers, symbols, or command snippets)
  3. Gaps or unreadable/sensitive paths that the main agent must handle itself
</rules>''';

  final ExploreModelFactory modelFactory;
  final AgentOutputStore outputStore;
  final FileSystemAdapter? fileSystem;
  final AgentSessionRegistry? sessionRegistry;
  final String? currentSessionId;
  final ExploreReadOnlyCommandRunner? runReadOnlyShell;
  final DangerousCommandsPolicy? dangerousPolicy;
  final bool dlpRedactionEnabled;
  final int? contextWindowTokens;
  final int maxModelRequests;
  final int maxShellCalls;
  final Duration maxElapsed;
  final int maxReturnChars;
  final AgentConcurrencyLimiter _ioLimiter;

  /// Builds a restricted [AgentToolRegistry] exposing ONLY read-only tools.
  static AgentToolRegistry buildReadOnlyRegistry({
    required bool allowReadOnlyBash,
  }) {
    final full = AgentToolRegistry.build(
      webSearchEnabled: false,
      fileWriteEnabled: false,
      skillsEnabled: false,
      planEnabled: false,
      notesEnabled: false,
      exploreEnabled: false,
      imageInputEnabled: false,
    );
    final allowed = <String>{
      ...allowedToolNames,
      if (!allowReadOnlyBash) ...const <String>{},
    };
    if (!allowReadOnlyBash) allowed.remove('bash');
    // Construct strictly from allowed names (unlike registry.limitedTo which
    // forces ask_user_question and bash).
    return AgentToolRegistry.fromDefinitions(
      full.definitions.where((d) => allowed.contains(d.name)).toList(),
    );
  }

  /// Executes a single isolated read-only exploration task and returns compact
  /// structured evidence.
  Future<({String content, bool isError})> run({
    required String task,
    String? scope,
    bool Function()? isParentCancelled,
  }) async {
    final trimmedTask = task.trim();
    if (trimmedTask.isEmpty) {
      return (content: '[explore failed] task is required.', isError: true);
    }

    final prompt = StringBuffer('Exploration task:\n$trimmedTask');
    if (scope != null && scope.trim().isNotEmpty) {
      prompt.write('\n\nTarget scope:\n${scope.trim()}');
    }
    if (fileSystem?.currentDirectory != null) {
      prompt.write('\n\nWorking directory: ${fileSystem!.currentDirectory}');
    }

    final subHistory = AgentConversationHistory()
      ..add(AgentConversationItem.text(role: 'user', content: prompt.toString()));

    final registry = buildReadOnlyRegistry(
      allowReadOnlyBash: runReadOnlyShell != null,
    );
    final model = modelFactory(systemPrompt);
    final budget = AgentExecutionBudget(
      maxModelRequests: maxModelRequests,
      maxShellCalls: maxShellCalls,
      maxElapsed: maxElapsed,
    );

    String lastAssistantText = '';
    String? failureMessage;

    final subRunner = AgentRunner(
      history: subHistory,
      model: model,
      registry: () => registry,
      contextBudget: AgentContextBudget.forContextWindow(contextWindowTokens),
      budget: budget,
      maxReadOnlyConcurrency: 2,
      isConcurrentReadOnly: (call) => call.name != 'bash',
      saveOutput: (out) async {
        try {
          return await outputStore.save(out);
        } catch (_) {
          return null;
        }
      },
      executeTool: (call, runner) => _executeSubTool(
        call,
        isCancelled: () =>
            runner.isCancelled || (isParentCancelled?.call() == true),
      ),
    );

    Timer? cancelPoll;
    if (isParentCancelled != null) {
      cancelPoll = Timer.periodic(const Duration(milliseconds: 80), (timer) {
        if (isParentCancelled()) {
          subRunner.cancel();
          timer.cancel();
        }
      });
    }

    final unsubscribe = subRunner.subscribe((event) {
      switch (event) {
        case AgentResponseCompleted(:final displayText):
          if (displayText.trim().isNotEmpty) {
            lastAssistantText = displayText.trim();
          }
        case AgentRunFailed(:final message):
          failureMessage = message;
        default:
          break;
      }
    });

    try {
      await subRunner.run();
    } finally {
      cancelPoll?.cancel();
      unsubscribe();
    }

    if (isParentCancelled?.call() == true || subRunner.isCancelled) {
      return (content: '[explore cancelled]', isError: true);
    }
    if (failureMessage != null && lastAssistantText.isEmpty) {
      return (content: '[explore failed] $failureMessage', isError: true);
    }
    final summary = lastAssistantText.isEmpty
        ? '[explore completed without a final summary; '
              'state=${subRunner.state.name}, turns=${subRunner.iteration}]'
        : lastAssistantText;

    final bounded = await _boundSummary(summary);
    return (
      content: '[Explore report (${subRunner.iteration} turn(s))]\n$bounded',
      isError: false,
    );
  }

  Future<AgentToolExecution> _executeSubTool(
    AgentToolCall call, {
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) return const AgentToolExecution.stopped();

    if (!allowedToolNames.contains(call.name)) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content:
              '[explore blocked] Tool "${call.name}" is not permitted in the '
              'read-only explore subagent.',
          isError: true,
        ),
      );
    }

    if (AgentSessionReadTools.toolNames.contains(call.name)) {
      final reg = sessionRegistry;
      if (reg == null) {
        return AgentToolExecution.completed(
          AgentToolResult(
            toolCallId: call.id,
            content: '[explore failed] Session registry is unavailable.',
            isError: true,
          ),
        );
      }
      final res = await AgentSessionReadTools(
        registry: reg,
        currentSessionId: currentSessionId ?? '',
      ).execute(call.name, call.arguments);
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: res.content,
          isError: res.isError,
        ),
      );
    }

    if (call.name == 'bash') {
      return _executeReadOnlyBash(call, isCancelled: isCancelled);
    }

    // Bounded read tools (never confirm sensitive paths interactively).
    final maxReadBytes = AgentReadTools.maxReadBytesForContextWindow(
      contextWindowTokens,
    );
    final res = await _ioLimiter.run(
      () => AgentReadTools(
        outputStore: outputStore,
        fileSystem: fileSystem,
        maxReadBytes: maxReadBytes,
        confirmSensitiveRead: null, // Rejects sensitive reads without UI prompt
        remoteExec: runReadOnlyShell == null
            ? null
            : (cmd) async {
                final exec = await runReadOnlyShell!(
                  cmd,
                  isCancelled: isCancelled,
                );
                return exec?.output;
              },
      ).execute(call.name, call.arguments),
    );
    final llmText = dlpRedactionEnabled
        ? SecretRedactor.redact(res.content)
        : res.content;
    return AgentToolExecution.completed(
      AgentToolResult(
        toolCallId: call.id,
        content: llmText,
        isError: res.isError,
      ),
    );
  }

  Future<AgentToolExecution> _executeReadOnlyBash(
    AgentToolCall call, {
    required bool Function() isCancelled,
  }) async {
    final runner = runReadOnlyShell;
    if (runner == null) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: '[explore blocked] Shell execution is unavailable.',
          isError: true,
        ),
      );
    }
    final command = (call.arguments['command'] as String? ?? '').trim();
    if (command.isEmpty) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: '[explore failed] command is required.',
          isError: true,
        ),
      );
    }
    final safetyReason = CommandSafety.reason(command);
    if (safetyReason != null) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content: '[explore blocked] $safetyReason',
          isError: true,
        ),
      );
    }
    if (!CommandReadOnly.isReadOnly(command)) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content:
              '[explore blocked] Only provably read-only commands are '
              'permitted in the explore subagent.',
          isError: true,
        ),
      );
    }
    final assessment = CommandRisk.assess(
      command: command,
      aiLevel: call.arguments['risk_level'] as String?,
      aiReason: call.arguments['risk_reason'] as String?,
      policy: dangerousPolicy ?? DangerousCommandsPolicy(),
    );
    if (assessment.level != CommandRiskLevel.normal) {
      return AgentToolExecution.completed(
        AgentToolResult(
          toolCallId: call.id,
          content:
              '[explore blocked] Command requires elevated risk review '
              '(${assessment.reason}); report this to the main agent instead.',
          isError: true,
        ),
      );
    }

    final exec = await _ioLimiter.run(
      () => runner(command, isCancelled: isCancelled),
    );
    if (isCancelled() || exec == null) {
      return const AgentToolExecution.stopped();
    }
    var out = exec.output;
    if (out.length > 4096) {
      AgentOutputReference? ref;
      try {
        ref = await outputStore.save(out);
      } catch (_) {}
      final head = out.substring(0, 1800);
      final tail = out.substring(out.length - 1800);
      final refLine = ref == null ? '' : '[output_artifact id=${ref.id}]\n';
      out = '$refLine$head\n... [${out.length - 3600} chars elided] ...\n$tail';
    }
    if (dlpRedactionEnabled) {
      out = SecretRedactor.redact(out);
    }
    return AgentToolExecution.completed(
      AgentToolResult(
        toolCallId: call.id,
        content: '[exit_code=${exec.exitCode ?? 'unknown'}]\n$out',
        isError: exec.exitCode != null && exec.exitCode != 0,
      ),
    );
  }

  Future<String> _boundSummary(String text) async {
    if (text.length <= maxReturnChars) return text;
    AgentOutputReference? ref;
    try {
      ref = await outputStore.save(text);
    } catch (_) {}
    final head = text.substring(0, maxReturnChars - 400);
    final refNote = ref == null
        ? ''
        : ' Full report saved in artifact id=${ref.id} (use read_output/grep_output).';
    return '$head\n... [explore report truncated; ${text.length} chars total.$refNote]';
  }
}

/// Model adapter for [AgentExploreSubagent] that applies the read-only system
/// prompt and tool allow-list via [LlmService.chatStream].
class ExploreLlmAgentModel implements AgentModel {
  ExploreLlmAgentModel({
    required this.config,
    required this.systemPrompt,
    required this.allowedToolNames,
    String? conversationId,
  }) : _session = AgentStreamClientSession(conversationId: conversationId);

  final AgentConfig config;
  final String systemPrompt;
  final Set<String> allowedToolNames;
  final AgentStreamClientSession _session;
  void Function()? _cancel;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) async* {
    final request = LlmService.chatStream(
      config: config,
      messages: messages,
      session: _session,
      profile: AgentRequestProfile(
        systemPromptOverride: systemPrompt,
        allowedNativeToolNames: allowedToolNames,
        strictToolAllowList: true,
        planEnabled: false,
        notesEnabled: false,
        exploreEnabled: false,
      ),
    );
    _cancel = request.cancel;
    try {
      yield* request.stream;
    } finally {
      if (identical(_cancel, request.cancel)) _cancel = null;
    }
  }

  @override
  Future<String?> summarize(String prompt) =>
      LlmService.compactConversation(config: config, prompt: prompt);

  @override
  void reset() => _session.reset();

  @override
  void close() {
    _cancel?.call();
    _cancel = null;
    _session.close(force: true);
  }
}
