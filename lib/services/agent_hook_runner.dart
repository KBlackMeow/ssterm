import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'agent_hook_config.dart';

/// Result of running one or more hooks for a lifecycle event.
class AgentHookOutcome {
  const AgentHookOutcome({
    this.blocked = false,
    this.reason,
    this.additionalContexts = const [],
  });

  static const AgentHookOutcome allow = AgentHookOutcome();

  final bool blocked;
  final String? reason;
  final List<String> additionalContexts;

  String get combinedAdditionalContext => additionalContexts
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .join('\n\n');
}

/// Diagnostic result returned by [AgentHookRunner.testRun] for Settings UI
/// one-click hook testing.
class AgentHookTestResult {
  const AgentHookTestResult({
    required this.exitCode,
    required this.timedOut,
    required this.elapsedMs,
    required this.stdoutText,
    required this.stderrText,
    required this.outcome,
  });

  final int? exitCode;
  final bool timedOut;
  final int elapsedMs;
  final String stdoutText;
  final String stderrText;
  final AgentHookOutcome outcome;
}

typedef HookCommandExecutor =
    Future<({int? exitCode, String stdout, String stderr, bool timedOut})>
    Function(
      String command, {
      required String stdinJson,
      required Duration timeout,
      String? workingDirectory,
      Map<String, String>? environment,
    });

/// Lightweight, Claude Code protocol-compatible Hook runner.
///
/// Safety and resilience guarantees:
/// - Desktop-only (`macOS`, `Linux`, `Windows`); mobile platforms no-op cleanly.
/// - **Fail-open** on timeouts, spawn errors, or unexpected exit codes != 0/2.
/// - `exit 0` allows (unless JSON stdout explicitly sets `decision: "block"` /
///   `"deny"`), extracting optional `additionalContext`.
/// - `exit 2` hard-blocks with `reason` (from JSON or stderr).
/// - `PreToolUse` NEVER mutates tool arguments and can NEVER bypass built-in
///   [CommandSafety], [CommandRisk], [SensitivePathPolicy], or file-write
///   approval gates.
/// - `Stop` passes `stop_hook_active` and is bounded to at most 2 blocks per
///   task by [AgentRunner].
class AgentHookRunner {
  AgentHookRunner({
    required this.configLoader,
    HookCommandExecutor? executor,
    this.desktopOverride,
    this.log,
  }) : _executor = executor ?? _defaultShellExecutor;

  factory AgentHookRunner.fromStore(
    AgentHookConfigStore store, {
    HookCommandExecutor? executor,
    bool? desktopOverride,
    void Function(String message)? log,
  }) => AgentHookRunner(
    configLoader: () => Future<AgentHookConfiguration>.value(store.loadSync()),
    executor: executor,
    desktopOverride: desktopOverride,
    log: log,
  );

  final Future<AgentHookConfiguration> Function() configLoader;
  final HookCommandExecutor _executor;
  final bool? desktopOverride;
  final void Function(String message)? log;

  static const int maxStopHookBlocks = 2;

  static bool get isDesktopPlatform =>
      Platform.isMacOS || Platform.isLinux || Platform.isWindows;

  bool get isSupported => desktopOverride ?? isDesktopPlatform;

  Future<AgentHookOutcome> runUserPromptSubmit({
    required String prompt,
    String? sessionId,
    String? cwd,
  }) => _runEvent(
    event: AgentHookEvent.userPromptSubmit,
    payload: {
      'hook_event_name': AgentHookEvent.userPromptSubmit.wireName,
      'session_id': ?sessionId,
      'cwd': ?cwd,
      'prompt': prompt,
    },
    cwd: cwd,
  );

  Future<AgentHookOutcome> runPreToolUse({
    required String toolName,
    required Map<String, Object?> toolInput,
    String? toolCallId,
    String? sessionId,
    String? cwd,
  }) => _runEvent(
    event: AgentHookEvent.preToolUse,
    toolName: toolName,
    payload: {
      'hook_event_name': AgentHookEvent.preToolUse.wireName,
      'session_id': ?sessionId,
      'cwd': ?cwd,
      'tool_name': toolName,
      'tool_use_id': ?toolCallId,
      'tool_input': toolInput,
    },
    cwd: cwd,
  );

  Future<AgentHookOutcome> runPostToolUse({
    required String toolName,
    required Map<String, Object?> toolInput,
    required String toolResponse,
    required bool isError,
    String? toolCallId,
    String? sessionId,
    String? cwd,
  }) => _runEvent(
    event: AgentHookEvent.postToolUse,
    toolName: toolName,
    payload: {
      'hook_event_name': AgentHookEvent.postToolUse.wireName,
      'session_id': ?sessionId,
      'cwd': ?cwd,
      'tool_name': toolName,
      'tool_use_id': ?toolCallId,
      'tool_input': toolInput,
      'tool_response': toolResponse.length <= 16000
          ? toolResponse
          : '${toolResponse.substring(0, 16000)}\n...[truncated]',
      'is_error': isError,
    },
    cwd: cwd,
  );

  Future<AgentHookOutcome> runStop({
    required bool stopHookActive,
    required String lastAssistantMessage,
    String? sessionId,
    String? cwd,
  }) => _runEvent(
    event: AgentHookEvent.stop,
    payload: {
      'hook_event_name': AgentHookEvent.stop.wireName,
      'session_id': ?sessionId,
      'cwd': ?cwd,
      'stop_hook_active': stopHookActive,
      'last_assistant_message': lastAssistantMessage,
    },
    cwd: cwd,
  );

  /// Runs a single hook entry with a sample payload for Settings UI testing.
  Future<AgentHookTestResult> testRun(
    AgentHookEntry entry, {
    String? cwd,
  }) async {
    final samplePayload = switch (entry.event) {
      AgentHookEvent.userPromptSubmit => {
        'hook_event_name': entry.event.wireName,
        'session_id': 'test-session',
        'cwd': ?cwd,
        'prompt': 'Sample test prompt from SSTerm Settings',
      },
      AgentHookEvent.preToolUse => {
        'hook_event_name': entry.event.wireName,
        'session_id': 'test-session',
        'cwd': ?cwd,
        'tool_name': 'bash',
        'tool_use_id': 'call_test_1',
        'tool_input': {'command': 'echo hello'},
      },
      AgentHookEvent.postToolUse => {
        'hook_event_name': entry.event.wireName,
        'session_id': 'test-session',
        'cwd': ?cwd,
        'tool_name': 'bash',
        'tool_use_id': 'call_test_1',
        'tool_input': {'command': 'echo hello'},
        'tool_response': 'hello',
        'is_error': false,
      },
      AgentHookEvent.stop => {
        'hook_event_name': entry.event.wireName,
        'session_id': 'test-session',
        'cwd': ?cwd,
        'stop_hook_active': false,
        'last_assistant_message': 'Done.',
      },
    };
    final sw = Stopwatch()..start();
    final res = await _executeOne(entry, samplePayload, cwd: cwd);
    sw.stop();
    return AgentHookTestResult(
      exitCode: res.exitCode,
      timedOut: res.timedOut,
      elapsedMs: sw.elapsedMilliseconds,
      stdoutText: res.stdout,
      stderrText: res.stderr,
      outcome: _interpret(entry, res),
    );
  }

  Future<AgentHookOutcome> _runEvent({
    required AgentHookEvent event,
    required Map<String, Object?> payload,
    String? toolName,
    String? cwd,
  }) async {
    if (!isSupported) return AgentHookOutcome.allow;
    final AgentHookConfiguration config;
    try {
      config = await configLoader();
    } catch (error) {
      log?.call('hook_load_error event=${event.wireName} err=$error');
      return AgentHookOutcome.allow;
    }
    final hooks = config.activeHooksFor(event, toolName: toolName);
    if (hooks.isEmpty) return AgentHookOutcome.allow;

    final contexts = <String>[];
    for (final hook in hooks) {
      final raw = await _executeOne(hook, payload, cwd: cwd);
      final outcome = _interpret(hook, raw);
      if (outcome.additionalContexts.isNotEmpty) {
        contexts.addAll(outcome.additionalContexts);
      }
      if (outcome.blocked) {
        return AgentHookOutcome(
          blocked: true,
          reason: outcome.reason ?? 'Blocked by hook ${hook.id}',
          additionalContexts: contexts,
        );
      }
    }
    return AgentHookOutcome(
      blocked: false,
      additionalContexts: contexts,
    );
  }

  Future<({int? exitCode, String stdout, String stderr, bool timedOut})>
  _executeOne(
    AgentHookEntry hook,
    Map<String, Object?> payload, {
    String? cwd,
  }) async {
    try {
      return await _executor(
        hook.command,
        stdinJson: jsonEncode(payload),
        timeout: Duration(milliseconds: hook.timeoutMs),
        workingDirectory: hook.workingDirectory ?? cwd,
        environment: {
          'SSTERM_HOOK_EVENT': hook.event.wireName,
          'SSTERM_HOOK_ID': hook.id,
          if (hook.skillId != null) 'SSTERM_SKILL_ID': hook.skillId!,
        },
      );
    } catch (error) {
      log?.call('hook_exec_error id=${hook.id} err=$error');
      return (exitCode: null, stdout: '', stderr: '$error', timedOut: false);
    }
  }

  AgentHookOutcome _interpret(
    AgentHookEntry hook,
    ({int? exitCode, String stdout, String stderr, bool timedOut}) result,
  ) {
    if (result.timedOut) {
      log?.call(
        'hook_timeout_fail_open id=${hook.id} timeout_ms=${hook.timeoutMs}',
      );
      return AgentHookOutcome.allow;
    }

    final parsedJson = _tryParseJsonMap(result.stdout);
    final decision = _extractDecision(parsedJson);
    final reason = _extractReason(parsedJson);
    final additionalContext = _extractAdditionalContext(parsedJson);

    if (result.exitCode == 2) {
      final blockReason = (reason != null && reason.isNotEmpty)
          ? reason
          : (result.stderr.trim().isNotEmpty
                ? result.stderr.trim()
                : 'Blocked by hook ${hook.id} (exit 2)');
      log?.call('hook_blocked id=${hook.id} exit=2');
      return AgentHookOutcome(
        blocked: true,
        reason: blockReason,
        additionalContexts: additionalContext == null
            ? const []
            : [additionalContext],
      );
    }

    if (result.exitCode == 0) {
      final isBlockDecision = decision == 'block' || decision == 'deny';
      if (isBlockDecision) {
        log?.call('hook_blocked id=${hook.id} decision=$decision');
        return AgentHookOutcome(
          blocked: true,
          reason: (reason != null && reason.isNotEmpty)
              ? reason
              : 'Blocked by hook ${hook.id}',
          additionalContexts: additionalContext == null
              ? const []
              : [additionalContext],
        );
      }
      return AgentHookOutcome(
        blocked: false,
        additionalContexts: additionalContext == null
            ? const []
            : [additionalContext],
      );
    }

    // Any other non-zero exit code or spawn failure -> fail-open with log.
    log?.call(
      'hook_fail_open id=${hook.id} exit=${result.exitCode} '
      'stderr=${result.stderr.trim().replaceAll('\n', ' ')}',
    );
    return AgentHookOutcome.allow;
  }

  static Map<String, Object?>? _tryParseJsonMap(String stdoutText) {
    final trimmed = stdoutText.trim();
    if (trimmed.isEmpty || !trimmed.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (_) {}
    return null;
  }

  static String? _extractDecision(Map<String, Object?>? json) {
    if (json == null) return null;
    final direct = json['decision'];
    if (direct is String && direct.trim().isNotEmpty) {
      return direct.trim().toLowerCase();
    }
    final specific = json['hookSpecificOutput'];
    if (specific is Map) {
      final perm = specific['permissionDecision'];
      if (perm is String && perm.trim().isNotEmpty) {
        return perm.trim().toLowerCase();
      }
    }
    return null;
  }

  static String? _extractReason(Map<String, Object?>? json) {
    if (json == null) return null;
    final direct = json['reason'];
    if (direct is String && direct.trim().isNotEmpty) return direct.trim();
    final specific = json['hookSpecificOutput'];
    if (specific is Map) {
      final r = specific['permissionDecisionReason'];
      if (r is String && r.trim().isNotEmpty) return r.trim();
    }
    return null;
  }

  static String? _extractAdditionalContext(Map<String, Object?>? json) {
    if (json == null) return null;
    final direct = json['additionalContext'];
    if (direct is String && direct.trim().isNotEmpty) return direct.trim();
    final specific = json['hookSpecificOutput'];
    if (specific is Map) {
      final ctx = specific['additionalContext'];
      if (ctx is String && ctx.trim().isNotEmpty) return ctx.trim();
    }
    return null;
  }

  static Future<({int? exitCode, String stdout, String stderr, bool timedOut})>
  _defaultShellExecutor(
    String command, {
    required String stdinJson,
    required Duration timeout,
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    final String executable;
    final List<String> args;
    if (Platform.isWindows) {
      executable = Platform.environment['COMSPEC'] ?? 'cmd.exe';
      args = ['/c', command];
    } else {
      executable = '/bin/sh';
      args = ['-c', command];
    }
    final process = await Process.start(
      executable,
      args,
      workingDirectory:
          workingDirectory != null && Directory(workingDirectory).existsSync()
          ? workingDirectory
          : null,
      environment: environment,
      includeParentEnvironment: true,
      runInShell: false,
    );
    try {
      process.stdin.add(utf8.encode(stdinJson));
      await process.stdin.close();
    } catch (_) {
      // Command may exit before reading stdin.
    }

    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    var timedOut = false;
    int? exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      timedOut = true;
      process.kill(ProcessSignal.sigterm);
      await Future.any<void>([
        process.exitCode.then<void>((_) {}),
        Future<void>.delayed(const Duration(milliseconds: 500)),
      ]);
      process.kill(ProcessSignal.sigkill);
    }
    final out = await stdoutFuture.timeout(
      const Duration(seconds: 1),
      onTimeout: () => '',
    );
    final err = await stderrFuture.timeout(
      const Duration(seconds: 1),
      onTimeout: () => '',
    );
    return (exitCode: exitCode, stdout: out, stderr: err, timedOut: timedOut);
  }
}
