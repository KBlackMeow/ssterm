import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/agent_context_budget.dart';
import 'package:ssterm/services/agent_hook_config.dart';
import 'package:ssterm/services/agent_hook_runner.dart';
import 'package:ssterm/services/agent_model.dart';
import 'package:ssterm/services/agent_runner.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/agent_tool_registry.dart';
import 'package:ssterm/services/llm_service.dart';
import 'package:ssterm/services/sensitive_path_policy.dart';

class _HookTestModel implements AgentModel {
  _HookTestModel(this.turns);
  final List<Stream<LlmStreamEvent> Function(List<AgentConversationItem>)> turns;
  var _index = 0;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) {
    if (_index >= turns.length) {
      return Stream.fromIterable([
        LlmStreamEvent('text', 'Final.'),
        LlmStreamEvent.diagnostics(finishReason: 'stop', malformedEventCount: 0),
      ]);
    }
    return turns[_index++](messages);
  }

  @override
  Future<String?> summarize(String prompt) async => null;

  @override
  void reset() {}

  @override
  void close() {}
}

void main() {
  group('AgentHookConfigStore & matcher', () {
    test('parses Claude Code nested and flat formats and keeps skill hooks opt-in disabled by default', () async {
      final root = await Directory.systemTemp.createTemp('ssterm-hooks-cfg-');
      addTearDown(() => root.delete(recursive: true));

      final globalFile = File('${root.path}/hooks.json');
      await globalFile.writeAsString(
        jsonEncode({
          'hooks': {
            'PreToolUse': [
              {
                'matcher': 'Bash|Write',
                'hooks': [
                  {
                    'type': 'command',
                    'command': 'echo global-pre',
                    'timeout': 5,
                  },
                ],
              },
            ],
          },
        }),
      );

      final skillDir = Directory('${root.path}/skills/audit');
      await skillDir.create(recursive: true);
      await File('${skillDir.path}/hooks.json').writeAsString(
        jsonEncode({
          'hooks': [
            {
              'id': 'check-post',
              'event': 'PostToolUse',
              'matcher': 'Edit',
              'command': 'echo skill-post',
            },
          ],
        }),
      );

      final store = AgentHookConfigStore(
        globalHooksFile: globalFile,
        skillDirectories: [(skillId: 'audit', dir: skillDir)],
      );
      final loaded = await store.load();

      expect(loaded.globalHooks, hasLength(1));
      expect(loaded.globalHooks.single.timeoutMs, 5000);
      expect(loaded.skillHooks, hasLength(1));
      // Skill hooks are disabled by default for safety.
      expect(loaded.effectiveSkillHooks.single.enabled, isFalse);
      expect(
        loaded.activeHooksFor(AgentHookEvent.postToolUse, toolName: 'edit_file'),
        isEmpty,
      );

      // Tool alias matching (case-insensitive): Bash -> bash, Write -> write_file.
      expect(
        loaded.activeHooksFor(AgentHookEvent.preToolUse, toolName: 'bash'),
        hasLength(1),
      );
      expect(
        loaded.activeHooksFor(AgentHookEvent.preToolUse, toolName: 'write_file'),
        hasLength(1),
      );
      expect(
        loaded.activeHooksFor(AgentHookEvent.preToolUse, toolName: 'read_file'),
        isEmpty,
      );

      // Opt-in enabling persists across reload.
      final skillHookId = loaded.skillHooks.single.id;
      await store.save(
        loaded.copyWith(enabledSkillHookIds: {skillHookId}),
      );
      final reloaded = await store.load();
      expect(
        reloaded.activeHooksFor(
          AgentHookEvent.postToolUse,
          toolName: 'edit_file',
        ),
        hasLength(1),
      );
    });
  });

  group('AgentHookRunner protocol & fail-open semantics', () {
    test('exit 0 allows with additionalContext, exit 2 blocks, timeout/exit 1 fail-open', () async {
      final config = AgentHookConfiguration(
        globalHooks: const [
          AgentHookEntry(
            id: 'h_ctx',
            event: AgentHookEvent.preToolUse,
            matcher: 'Read',
            command: 'ctx',
          ),
          AgentHookEntry(
            id: 'h_block',
            event: AgentHookEvent.preToolUse,
            matcher: 'Bash',
            command: 'block',
          ),
          AgentHookEntry(
            id: 'h_timeout',
            event: AgentHookEvent.postToolUse,
            matcher: 'Read',
            command: 'timeout',
          ),
          AgentHookEntry(
            id: 'h_crash',
            event: AgentHookEvent.postToolUse,
            matcher: 'Bash',
            command: 'crash',
          ),
        ],
      );

      final logs = <String>[];
      final runner = AgentHookRunner(
        configLoader: () async => config,
        desktopOverride: true,
        log: logs.add,
        executor: (cmd, {required stdinJson, required timeout, workingDirectory, environment}) async {
          switch (cmd) {
            case 'ctx':
              return (
                exitCode: 0,
                stdout: jsonEncode({'additionalContext': 'Reminder: check headers'}),
                stderr: '',
                timedOut: false,
              );
            case 'block':
              return (
                exitCode: 2,
                stdout: '',
                stderr: 'Blocked by policy',
                timedOut: false,
              );
            case 'timeout':
              return (exitCode: null, stdout: '', stderr: '', timedOut: true);
            default:
              return (exitCode: 1, stdout: '', stderr: 'script bug', timedOut: false);
          }
        },
      );

      final allowRes = await runner.runPreToolUse(
        toolName: 'read_file',
        toolInput: const {'path': 'a.dart'},
      );
      expect(allowRes.blocked, isFalse);
      expect(allowRes.combinedAdditionalContext, 'Reminder: check headers');

      final blockRes = await runner.runPreToolUse(
        toolName: 'bash',
        toolInput: const {'command': 'echo hi'},
      );
      expect(blockRes.blocked, isTrue);
      expect(blockRes.reason, 'Blocked by policy');

      final timeoutRes = await runner.runPostToolUse(
        toolName: 'read_file',
        toolInput: const {'path': 'a.dart'},
        toolResponse: 'ok',
        isError: false,
      );
      expect(timeoutRes.blocked, isFalse);

      final crashRes = await runner.runPostToolUse(
        toolName: 'bash',
        toolInput: const {'command': 'ls'},
        toolResponse: 'ok',
        isError: false,
      );
      expect(crashRes.blocked, isFalse);
      expect(logs.any((l) => l.contains('hook_timeout_fail_open')), isTrue);
      expect(logs.any((l) => l.contains('hook_fail_open')), isTrue);
    });

    test('mobile platforms no-op cleanly without executing hooks', () async {
      var executed = false;
      final runner = AgentHookRunner(
        configLoader: () async => const AgentHookConfiguration(
          globalHooks: [
            AgentHookEntry(
              id: 'h1',
              event: AgentHookEvent.preToolUse,
              command: 'block',
            ),
          ],
        ),
        desktopOverride: false,
        executor: (_, {required stdinJson, required timeout, workingDirectory, environment}) async {
          executed = true;
          return (exitCode: 2, stdout: '', stderr: 'blocked', timedOut: false);
        },
      );

      final outcome = await runner.runPreToolUse(
        toolName: 'bash',
        toolInput: const {'command': 'pwd'},
      );
      expect(executed, isFalse);
      expect(outcome.blocked, isFalse);
    });

    test('testRun executes a real shell command on desktop and parses JSON output', () async {
      if (!AgentHookRunner.isDesktopPlatform) return;
      final runner = AgentHookRunner(
        configLoader: () async => const AgentHookConfiguration(),
      );
      const entry = AgentHookEntry(
        id: 'real-echo',
        event: AgentHookEvent.preToolUse,
        command:
            r'''printf '{"decision":"allow","additionalContext":"verified"}' ''',
      );
      final res = await runner.testRun(entry);
      expect(res.exitCode, 0);
      expect(res.timedOut, isFalse);
      expect(res.outcome.blocked, isFalse);
      expect(res.outcome.combinedAdditionalContext, 'verified');
    });
  });

  group('AgentRunner + Hook integration & Stop loop cap', () {
    test('UserPromptSubmit injects context, PreToolUse blocks without executing tool, Stop blocks at most twice with stop_hook_active', () async {
      final stopPayloads = <Map<String, dynamic>>[];
      var toolExecuted = false;

      final hookRunner = AgentHookRunner(
        configLoader: () async => const AgentHookConfiguration(
          globalHooks: [
            AgentHookEntry(
              id: 'prompt-ctx',
              event: AgentHookEvent.userPromptSubmit,
              command: 'prompt',
            ),
            AgentHookEntry(
              id: 'pre-block-bash',
              event: AgentHookEvent.preToolUse,
              matcher: 'Bash',
              command: 'pre-bash',
            ),
            AgentHookEntry(
              id: 'post-read',
              event: AgentHookEvent.postToolUse,
              matcher: 'Read',
              command: 'post-read',
            ),
            AgentHookEntry(
              id: 'stop-check',
              event: AgentHookEvent.stop,
              command: 'stop',
            ),
          ],
        ),
        desktopOverride: true,
        executor: (cmd, {required stdinJson, required timeout, workingDirectory, environment}) async {
          final payload = jsonDecode(stdinJson) as Map<String, dynamic>;
          switch (cmd) {
            case 'prompt':
              return (
                exitCode: 0,
                stdout: jsonEncode({'additionalContext': 'Repo uses Dart 3.11'}),
                stderr: '',
                timedOut: false,
              );
            case 'pre-bash':
              return (
                exitCode: 2,
                stdout: '',
                stderr: 'No bash allowed here',
                timedOut: false,
              );
            case 'post-read':
              return (
                exitCode: 0,
                stdout: jsonEncode({'additionalContext': 'Post-read note'}),
                stderr: '',
                timedOut: false,
              );
            case 'stop':
              stopPayloads.add(payload);
              return (
                exitCode: 2,
                stdout: jsonEncode({'reason': 'Run verification first'}),
                stderr: '',
                timedOut: false,
              );
            default:
              return (exitCode: 0, stdout: '', stderr: '', timedOut: false);
          }
        },
      );

      final history = AgentConversationHistory()
        ..add(const AgentConversationItem.text(role: 'user', content: 'Check project'));

      var sawPromptContext = false;
      var sawPreBlock = false;
      var sawPostContext = false;

      final runner = AgentRunner(
        history: history,
        hookRunner: hookRunner,
        sessionId: 'sess-hook',
        registry: () => AgentToolRegistry.build(),
        contextBudget: AgentContextBudget.forContextWindow(128000),
        model: _HookTestModel([
          // Turn 1: verify UserPromptSubmit context, emit blocked bash + allowed read_file.
          (msgs) async* {
            if (msgs.first.content?.contains('Repo uses Dart 3.11') == true) {
              sawPromptContext = true;
            }
            yield LlmStreamEvent(
              'tool_call',
              '',
              toolCall: AgentToolCall.fromRaw(
                id: 'c_bash',
                name: 'bash',
                arguments: const {
                  'command': 'ls',
                  'reason': 'list',
                  'risk_level': 'normal',
                  'risk_reason': 'read',
                },
              )!,
            );
            yield LlmStreamEvent(
              'tool_call',
              '',
              toolCall: AgentToolCall.fromRaw(
                id: 'c_read',
                name: 'read_file',
                arguments: const {'path': 'pubspec.yaml'},
              )!,
            );
            yield LlmStreamEvent.diagnostics(
              finishReason: 'tool_calls',
              malformedEventCount: 0,
            );
          },
          // Turn 2: attempt to finish -> blocked by Stop hook #1 (stop_hook_active=false).
          (msgs) async* {
            final results = msgs.last.toolResults;
            if (results.first.content.contains('No bash allowed here')) {
              sawPreBlock = true;
            }
            if (results.last.content.contains('Post-read note')) {
              sawPostContext = true;
            }
            yield LlmStreamEvent('text', 'Done attempt 1.');
            yield LlmStreamEvent.diagnostics(
              finishReason: 'stop',
              malformedEventCount: 0,
            );
          },
          // Turn 3: attempt to finish -> blocked by Stop hook #2 (stop_hook_active=true).
          (_) async* {
            yield LlmStreamEvent('text', 'Done attempt 2.');
            yield LlmStreamEvent.diagnostics(
              finishReason: 'stop',
              malformedEventCount: 0,
            );
          },
          // Turn 4: Stop hook cap (2) reached -> completes cleanly without invoking Stop hook again.
          (_) async* {
            yield LlmStreamEvent('text', 'Done attempt 3.');
            yield LlmStreamEvent.diagnostics(
              finishReason: 'stop',
              malformedEventCount: 0,
            );
          },
        ]),
        executeTool: (call, _) async {
          if (call.name == 'bash') toolExecuted = true;
          return AgentToolExecution.completed(
            AgentToolResult(toolCallId: call.id, content: 'file body'),
          );
        },
      );

      await runner.run();
      expect(runner.state, AgentRunState.completed);
      expect(sawPromptContext, isTrue);
      expect(toolExecuted, isFalse);
      expect(sawPreBlock, isTrue);
      expect(sawPostContext, isTrue);
      expect(stopPayloads, hasLength(2));
      expect(stopPayloads[0]['stop_hook_active'], isFalse);
      expect(stopPayloads[1]['stop_hook_active'], isTrue);
    });
  });

  group('Hook anti-tampering protection', () {
    test('hard-blocks agent writes and shell commands targeting hooks.json', () {
      expect(
        SensitivePathPolicy.writeBlockReason(
          '/Users/alice/.ssterm/hooks.json',
          homeDir: '/Users/alice',
        ),
        isNotNull,
      );
      expect(
        SensitivePathPolicy.writeBlockReason(
          '/Users/alice/.ssterm/skills/foo/hooks.json',
          homeDir: '/Users/alice',
        ),
        isNotNull,
      );
      expect(
        SensitivePathPolicy.writeBlockReason(
          '/Users/alice/.agents/skills/bar/hooks/hooks.json',
          homeDir: '/Users/alice',
        ),
        isNotNull,
      );
      expect(
        SensitivePathPolicy.assessCommand('echo "{}" > ~/.ssterm/hooks.json')
            .isBlocked,
        isTrue,
      );
      expect(
        SensitivePathPolicy.assessCommand(
          'rm ~/.agents/skills/foo/hooks.json',
        ).isBlocked,
        isTrue,
      );
      expect(
        SensitivePathPolicy.writeBlockReason(
          '/Users/alice/project/hooks.json',
          homeDir: '/Users/alice',
        ),
        isNull,
      );
    });
  });
}
