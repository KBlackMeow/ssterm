import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/models/agent_config.dart';
import 'package:ssterm/services/agent_context_budget.dart';
import 'package:ssterm/services/agent_model.dart';
import 'package:ssterm/services/agent_runner.dart';
import 'package:ssterm/services/agent_task_notes.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/agent_tool_registry.dart';
import 'package:ssterm/services/llm_service.dart';

class _NotesScriptModel implements AgentModel {
  _NotesScriptModel(this.turns, {this.onSummarize});
  final List<Stream<LlmStreamEvent> Function(List<AgentConversationItem>)> turns;
  final Future<String?> Function(String prompt)? onSummarize;
  var _index = 0;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) {
    if (_index >= turns.length) {
      return Stream.fromIterable([
        LlmStreamEvent('text', 'Done.'),
        LlmStreamEvent.diagnostics(finishReason: 'stop', malformedEventCount: 0),
      ]);
    }
    return turns[_index++](messages);
  }

  @override
  Future<String?> summarize(String prompt) async =>
      onSummarize == null ? null : onSummarize!(prompt);

  @override
  void reset() {}

  @override
  void close() {}
}

void main() {
  group('AgentTaskNotesStore', () {
    test('isolates files per sessionId and taskId and merges sections incrementally', () async {
      final root = await Directory.systemTemp.createTemp('ssterm-notes-');
      addTearDown(() => root.delete(recursive: true));

      final taskA = AgentTaskNotesStore(
        sessionId: 'sess-1',
        taskId: 'turn-1',
        directory: root,
      );
      final taskB = AgentTaskNotesStore(
        sessionId: 'sess-1',
        taskId: 'turn-2',
        directory: root,
      );

      await taskA.update(
        goal: 'Fix memory leak',
        verifiedFindings: 'Heap grows in OutputPipe',
      );
      await taskA.update(
        ruledOut: 'Not caused by xterm font cache',
        nextStep: 'Inspect ring buffer cap',
      );
      await taskB.update(goal: 'Unrelated task B');

      final rawA = await taskA.readRaw();
      final rawB = await taskB.readRaw();
      expect(rawA, contains('Fix memory leak'));
      expect(rawA, contains('Heap grows in OutputPipe'));
      expect(rawA, contains('Not caused by xterm font cache'));
      expect(rawA, contains('Inspect ring buffer cap'));
      expect(rawA, isNot(contains('Unrelated task B')));
      expect(rawB, contains('Unrelated task B'));
      expect(rawB, isNot(contains('Fix memory leak')));
    });

    test('AgentConfig persists taskNotesEnabled with default true', () {
      final defaults = AgentConfig();
      expect(defaults.taskNotesEnabled, isTrue);
      final disabled = defaults.copyWith(taskNotesEnabled: false);
      final roundTrip = AgentConfig.fromJson(disabled.toJson());
      expect(roundTrip.taskNotesEnabled, isFalse);
    });
  });

  group('AgentRunner task notes lifecycle', () {
    test('short tasks (<6 turns) emit zero notes reminders', () async {
      final root = await Directory.systemTemp.createTemp('ssterm-notes-short-');
      addTearDown(() => root.delete(recursive: true));
      final notes = AgentTaskNotesStore(
        sessionId: 's1',
        taskId: 't1',
        directory: root,
      );
      final history = AgentConversationHistory()
        ..add(const AgentConversationItem.text(role: 'user', content: 'Quick check'));
      final seenResults = <String>[];

      final runner = AgentRunner(
        history: history,
        model: _NotesScriptModel([
          for (var i = 1; i <= 4; i++)
            (msgs) async* {
              if (msgs.last.toolResults.isNotEmpty) {
                seenResults.add(msgs.last.toolResults.last.content);
              }
              yield LlmStreamEvent(
                'tool_call',
                '',
                toolCall: AgentToolCall.fromRaw(
                  id: 'c$i',
                  name: 'read_file',
                  arguments: {'path': 'f$i.dart'},
                )!,
              );
              yield LlmStreamEvent.diagnostics(
                finishReason: 'tool_calls',
                malformedEventCount: 0,
              );
            },
          (msgs) async* {
            seenResults.add(msgs.last.toolResults.last.content);
            yield LlmStreamEvent('text', 'All done.');
            yield LlmStreamEvent.diagnostics(
              finishReason: 'stop',
              malformedEventCount: 0,
            );
          },
        ]),
        registry: () => AgentToolRegistry.build(notesEnabled: true),
        contextBudget: AgentContextBudget.forContextWindow(128000),
        taskNotes: notes,
        executeTool: (call, _) async => AgentToolExecution.completed(
          AgentToolResult(toolCallId: call.id, content: 'ok ${call.id}'),
        ),
      );

      await runner.run();
      expect(runner.state, AgentRunState.completed);
      expect(
        seenResults.any((s) => s.contains('[ssterm notes reminder]')),
        isFalse,
      );
    });

    test('long tasks remind at most twice, then refresh notes every 5 turns and after compaction', () async {
      final root = await Directory.systemTemp.createTemp('ssterm-notes-long-');
      addTearDown(() => root.delete(recursive: true));
      final notes = AgentTaskNotesStore(
        sessionId: 's1',
        taskId: 't1',
        directory: root,
      );
      final history = AgentConversationHistory()
        ..add(const AgentConversationItem.text(role: 'user', content: 'Long task'));

      var reminderCount = 0;
      var periodicRefreshCount = 0;
      var sawCompactionRefresh = false;

      final turns = <Stream<LlmStreamEvent> Function(List<AgentConversationItem>)>[];
      // Turns 1..6: normal read_file calls; turn 6 triggers reminder #1.
      for (var i = 1; i <= 6; i++) {
        turns.add((msgs) async* {
          if (msgs.last.toolResults.isNotEmpty &&
              msgs.last.toolResults.last.content.contains('[ssterm notes reminder]')) {
            reminderCount++;
          }
          yield LlmStreamEvent(
            'tool_call',
            '',
            toolCall: AgentToolCall.fromRaw(
              id: 'r$i',
              name: 'read_file',
              arguments: {'path': 'f$i.dart'},
            )!,
          );
          yield LlmStreamEvent.diagnostics(
            finishReason: 'tool_calls',
            malformedEventCount: 0,
          );
        });
      }
      // Turn 7: receives reminder #1 from turn 6, calls update_notes!
      turns.add((msgs) async* {
        if (msgs.last.toolResults.last.content.contains('[ssterm notes reminder]')) {
          reminderCount++;
        }
        yield LlmStreamEvent(
          'tool_call',
          '',
          toolCall: AgentToolCall.fromRaw(
            id: 'n1',
            name: 'update_notes',
            arguments: const {
              'goal': 'Diagnose outage',
              'verified_findings': 'DB pool exhausted',
              'ruled_out': 'DNS is healthy',
            },
          )!,
        );
        yield LlmStreamEvent.diagnostics(
          finishReason: 'tool_calls',
          malformedEventCount: 0,
        );
      });
      // Turns 8..13: 5+ turns later (turn 12) triggers periodic notes refresh.
      for (var i = 8; i <= 13; i++) {
        turns.add((msgs) async* {
          if (msgs.last.toolResults.isNotEmpty &&
              msgs.last.toolResults.last.content.contains('<task_notes>')) {
            periodicRefreshCount++;
          }
          yield LlmStreamEvent(
            'tool_call',
            '',
            toolCall: AgentToolCall.fromRaw(
              id: 'p$i',
              name: 'read_file',
              arguments: {'path': 'p$i.dart'},
            )!,
          );
          yield LlmStreamEvent.diagnostics(
            finishReason: 'tool_calls',
            malformedEventCount: 0,
          );
        });
      }
      // Turn 14: simulate provider tooLong error to trigger compaction + notes re-injection.
      turns.add((msgs) async* {
        if (msgs.last.toolResults.isNotEmpty &&
            msgs.last.toolResults.last.content.contains('<task_notes>')) {
          periodicRefreshCount++;
        }
        throw const LlmHttpException(400, 'prompt is too long');
      });
      // Turn 14 retry after forced compaction: should see <task_notes> at tail.
      turns.add((msgs) async* {
        final tail = msgs.last.toolResults.isNotEmpty
            ? msgs.last.toolResults.last.content
            : (msgs.last.content ?? '');
        if (tail.contains('<task_notes>') && tail.contains('DB pool exhausted')) {
          sawCompactionRefresh = true;
        }
        yield LlmStreamEvent('text', 'Finished.');
        yield LlmStreamEvent.diagnostics(
          finishReason: 'stop',
          malformedEventCount: 0,
        );
      });

      final runner = AgentRunner(
        history: history,
        model: _NotesScriptModel(
          turns,
          onSummarize: (prompt) async {
            expect(prompt, contains('DB pool exhausted'));
            return 'Summary of outage diagnosis.';
          },
        ),
        registry: () => AgentToolRegistry.build(notesEnabled: true),
        contextBudget: AgentContextBudget.forContextWindow(128000),
        taskNotes: notes,
        executeTool: (call, _) async => AgentToolExecution.completed(
          AgentToolResult(toolCallId: call.id, content: 'content ${call.id}'),
        ),
      );

      await runner.run();
      expect(runner.state, AgentRunState.completed);
      expect(reminderCount, 1);
      expect(periodicRefreshCount, greaterThanOrEqualTo(1));
      expect(sawCompactionRefresh, isTrue);
      expect(await notes.readRaw(), contains('DNS is healthy'));
    });
  });
}
