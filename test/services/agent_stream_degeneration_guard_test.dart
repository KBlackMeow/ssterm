import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/agent_context_budget.dart';
import 'package:ssterm/services/agent_model.dart';
import 'package:ssterm/services/agent_provider_tools.dart';
import 'package:ssterm/services/agent_runner.dart';
import 'package:ssterm/services/agent_stream_degeneration_guard.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/agent_tool_registry.dart';
import 'package:ssterm/services/llm_service.dart';

class _ScriptedModel implements AgentModel {
  _ScriptedModel(this.streams);

  final List<Stream<LlmStreamEvent> Function()> streams;
  final requests = <List<AgentConversationItem>>[];
  int resets = 0;
  int closes = 0;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) {
    requests.add(List.of(messages));
    return streams.removeAt(0)();
  }

  @override
  Future<String?> summarize(String prompt) async => null;

  @override
  void reset() => resets++;

  @override
  void close() => closes++;
}

AgentRunner _makeRunner(
  _ScriptedModel model, {
  AgentConversationHistory? history,
}) => AgentRunner(
  history:
      history ??
      (AgentConversationHistory()
        ..add(AgentConversationItem.text(role: 'user', content: 'Check logs'))),
  model: model,
  contextBudget: AgentContextBudget.forContextWindow(128000),
  registry: () => AgentToolRegistry.build(
    skillsEnabled: false,
    planEnabled: false,
    fileWriteEnabled: false,
    webSearchEnabled: false,
  ),
  executeTool: (call, _) async => AgentToolExecution.completed(
    AgentToolResult(toolCallId: call.id, content: 'ok'),
  ),
  delay: (_) async {},
);

void main() {
  group('AgentStreamDegenerationGuard — protocol leakage', () {
    test('detects DeepSeek DSML malformed loop in reasoning quickly', () {
      final guard = AgentStreamDegenerationGuard();
      const leakUnit =
          '</｜DSML｜ invoke>\n'
          '</｜DSML｜ calls>   (Note: the tool call above was malformed.)'
          '</｜DSML｜ parameter>\n';

      // First chunk has 3 DSML tags already, triggering immediately.
      final first = guard.add(LlmStreamEvent('reasoning', leakUnit));
      expect(first, isNotNull);
      expect(first!.kind, StreamDegenerationKind.protocolLeak);
      expect(first.channel, 'reasoning');
    });

    test('detects Kimi, MiniMax, Qwen, and GLM leaked protocol tokens', () {
      for (final sample in [
        '<|tool_calls_section_begin|><|tool_call_begin|><|tool_call_argument_begin|>',
        '<minimax:tool_call>a</minimax:tool_call><minimax:tool_call>',
        '<|im_end|><|im_start|><|im_end|><|im_start|>',
        '<arg_key>cmd</arg_key><arg_value>ls</arg_value>',
      ]) {
        final guard = AgentStreamDegenerationGuard();
        final detected = guard.add(LlmStreamEvent('reasoning', sample));
        expect(
          detected?.kind,
          StreamDegenerationKind.protocolLeak,
          reason: 'Expected protocolLeak for: $sample',
        );
      }
    });

    test('does not false-positive when prose quotes a single DSML tag', () {
      final guard = AgentStreamDegenerationGuard();
      final d1 = guard.add(
        LlmStreamEvent(
          'text',
          'DeepSeek uses </｜DSML｜ invoke> internally for tool calls, and '
              'Qwen uses <tool_call> tags. Normally the server parses these.',
        ),
      );
      expect(d1, isNull);
    });
  });

  group('AgentStreamDegenerationGuard — generic repetition loops', () {
    test('detects Chinese/English repeating thought loop on any model', () {
      final guard = AgentStreamDegenerationGuard();
      StreamDegenerationDetection? detected;
      for (var i = 0; i < 10; i++) {
        detected = guard.add(
          LlmStreamEvent(
            'reasoning',
            'Let me double-check the configuration file again before answering.\n',
          ),
        );
        if (detected != null) break;
      }
      expect(detected, isNotNull);
      expect(detected!.kind, StreamDegenerationKind.repetitionLoop);
      expect(detected.channel, 'reasoning');
    });

    test('detects repeating sentence loop in text channel', () {
      final guard = AgentStreamDegenerationGuard();
      StreamDegenerationDetection? detected;
      for (var i = 0; i < 12; i++) {
        detected = guard.add(
          LlmStreamEvent(
            'text',
            '我现在需要重新检查这个配置文件的内容是否完整。\n',
          ),
        );
        if (detected != null) break;
      }
      expect(detected, isNotNull);
      expect(detected!.kind, StreamDegenerationKind.repetitionLoop);
      expect(detected.channel, 'text');
    });

    test('ignores ASCII dividers, markdown tables, and normal code', () {
      final guard = AgentStreamDegenerationGuard();
      expect(
        guard.add(LlmStreamEvent('text', '${'-' * 400}\n${'=' * 400}\n')),
        isNull,
      );
      expect(
        guard.add(
          LlmStreamEvent(
            'text',
            List.generate(30, (_) => '| --- | --- | --- |').join('\n'),
          ),
        ),
        isNull,
      );
      expect(
        guard.add(
          LlmStreamEvent(
            'text',
            List.generate(
              20,
              (i) => '  final item$i = values[$i]; // process entry $i',
            ).join('\n'),
          ),
        ),
        isNull,
      );
    });
  });

  group('AgentStreamDegenerationGuard.sanitizeReasoning', () {
    test('leaves clean reasoning untouched', () {
      const clean = 'Step 1: check disk usage.\nStep 2: inspect logs.';
      expect(AgentStreamDegenerationGuard.sanitizeReasoning(clean), clean);
    });

    test('strips leaked DSML lines while keeping clean prefix', () {
      const dirty =
          'Need to read config.yaml.\n'
          '</｜DSML｜ invoke>\n'
          '</｜DSML｜ calls>   (Note: the tool call above was malformed.)</｜DSML｜ parameter>';
      expect(
        AgentStreamDegenerationGuard.sanitizeReasoning(dirty),
        'Need to read config.yaml.',
      );
    });

    test('returns empty string when entire reasoning was leaked markup', () {
      const allDirty =
          '</｜DSML｜ invoke>\n</｜DSML｜ calls> (Note: the tool call above was malformed.)';
      expect(AgentStreamDegenerationGuard.sanitizeReasoning(allDirty), '');
    });
  });

  group('AgentProviderTools reasoning sanitization', () {
    test('sanitizes poisoned reasoningContent in OpenAI and Ollama messages', () {
      final toolCall = AgentToolCall.fromRaw(
        id: 'call_1',
        name: 'bash',
        arguments: {'command': 'ls'},
      )!;
      final transcript = [
        AgentConversationItem.text(role: 'user', content: 'List files'),
        AgentConversationItem.assistantToolCalls(
          [toolCall],
          reasoningContent:
              'Inspecting directory.\n'
              '</｜DSML｜ invoke>\n'
              '(Note: the tool call above was malformed.)',
        ),
        AgentConversationItem.toolResults([
          const AgentToolResult(toolCallId: 'call_1', content: 'README.md'),
        ]),
      ];

      final openAi = AgentProviderTools.openAiMessages(
        transcript,
        includeReasoningContent: true,
      );
      expect(openAi[1]['reasoning_content'], 'Inspecting directory.');

      final ollama = AgentProviderTools.ollamaMessages(transcript);
      expect(ollama[1]['thinking'], 'Inspecting directory.');
    });
  });

  group('AgentRunner degeneration circuit-breaker', () {
    test(
      'aborts DSML loop immediately, discards corrupted response, retries cleanly',
      () async {
        var emittedChunksAfterLeak = 0;
        final model = _ScriptedModel([
          () async* {
            yield LlmStreamEvent('reasoning', 'Checking system state...\n');
            yield LlmStreamEvent(
              'reasoning',
              '</｜DSML｜ invoke>\n</｜DSML｜ calls> '
                  '(Note: the tool call above was malformed.)</｜DSML｜ parameter>\n',
            );
            // Stream must be cancelled before reaching subsequent chunks.
            for (var i = 0; i < 20; i++) {
              emittedChunksAfterLeak++;
              yield LlmStreamEvent('reasoning', '</｜DSML｜ invoke>\n');
            }
          },
          () => Stream.fromIterable([
            LlmStreamEvent('reasoning', 'Recovered cleanly.'),
            LlmStreamEvent('text', 'Everything looks healthy. [TASK_COMPLETE]'),
          ]),
        ]);

        final events = <AgentRunnerEvent>[];
        final runner = _makeRunner(model);
        runner.subscribe(events.add);
        await runner.run();

        expect(runner.state, AgentRunState.completed);
        expect(model.resets, greaterThanOrEqualTo(1));
        expect(emittedChunksAfterLeak, 0);
        expect(events.whereType<AgentResponseDiscarded>(), hasLength(1));
        expect(events.whereType<AgentResponseStarted>(), hasLength(2));
        final completed = events.whereType<AgentResponseCompleted>().single;
        expect(completed.displayText, 'Everything looks healthy.');
        // Corrupted DSML reasoning never enters conversation history.
        expect(
          runner.history.every(
            (item) => !(item.content ?? '').contains('DSML') &&
                !(item.reasoningContent ?? '').contains('DSML'),
          ),
          isTrue,
        );
      },
    );

    test(
      'fails cleanly without polluting history after degeneration retries exhaust',
      () async {
        Stream<LlmStreamEvent> brokenTurn() async* {
          for (var i = 0; i < 10; i++) {
            yield LlmStreamEvent(
              'reasoning',
              'Let me check that again right now before doing anything.\n',
            );
          }
        }

        final model = _ScriptedModel([brokenTurn, brokenTurn, brokenTurn]);
        final events = <AgentRunnerEvent>[];
        final runner = _makeRunner(model);
        runner.subscribe(events.add);
        await runner.run();

        expect(runner.state, AgentRunState.failed);
        expect(model.requests, hasLength(3));
        expect(events.whereType<AgentResponseDiscarded>(), hasLength(3));
        final failed = events.whereType<AgentRunFailed>().single;
        expect(failed.message, contains('repetition loop'));
        // Only the original user message remains in history.
        expect(runner.history, hasLength(1));
      },
    );
  });
}
