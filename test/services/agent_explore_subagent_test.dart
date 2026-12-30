import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/agent_explore_subagent.dart';
import 'package:ssterm/services/agent_model.dart';
import 'package:ssterm/services/agent_output_store.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/file_write_service.dart';
import 'package:ssterm/services/llm_service.dart';

class _SubagentScriptModel implements AgentModel {
  _SubagentScriptModel(this.turns);
  final List<Stream<LlmStreamEvent> Function(List<AgentConversationItem>)> turns;
  var _index = 0;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) {
    if (_index >= turns.length) {
      return Stream.fromIterable([
        LlmStreamEvent('text', 'Final report.'),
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
  group('AgentExploreSubagent', () {
    test('read-only registry excludes all mutating, interactive, and recursive tools', () {
      final reg = AgentExploreSubagent.buildReadOnlyRegistry(
        allowReadOnlyBash: true,
      );
      expect(reg.names, containsAll(['read_file', 'grep_dir', 'glob_files', 'bash']));
      expect(reg.names, isNot(contains('write_file')));
      expect(reg.names, isNot(contains('edit_file')));
      expect(reg.names, isNot(contains('ask_user_question')));
      expect(reg.names, isNot(contains('explore')));
      expect(reg.names, isNot(contains('update_plan')));
      expect(reg.names, isNot(contains('update_notes')));
      expect(reg.names, isNot(contains('use_skill')));
    });

    test('blocks mutating bash commands and sensitive .env reads without prompting', () async {
      final dir = await Directory.systemTemp.createTemp('ssterm-explore-');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/.env').writeAsString('SECRET=topsecret\n');
      await File('${dir.path}/app.dart').writeAsString('void main() => print("ok");\n');

      var bashExecuted = false;
      final observedToolResults = <String>[];

      final subagent = AgentExploreSubagent(
        outputStore: AgentOutputStore(directory: dir, sessionId: 's1'),
        fileSystem: LocalFileSystemAdapter(cwdProvider: () => dir.path),
        runReadOnlyShell: (cmd, {required isCancelled}) async {
          bashExecuted = true;
          return (output: 'ran: $cmd', exitCode: 0);
        },
        modelFactory: (_) => _SubagentScriptModel([
          (_) async* {
            yield LlmStreamEvent(
              'tool_call',
              '',
              toolCall: AgentToolCall.fromRaw(
                id: 'c_write_bash',
                name: 'bash',
                arguments: const {
                  'command': 'touch pwned.txt',
                  'reason': 'try mutating',
                  'risk_level': 'normal',
                  'risk_reason': 'fake normal',
                },
              )!,
            );
            yield LlmStreamEvent(
              'tool_call',
              '',
              toolCall: AgentToolCall.fromRaw(
                id: 'c_env',
                name: 'read_file',
                arguments: {'path': '${dir.path}/.env'},
              )!,
            );
            yield LlmStreamEvent(
              'tool_call',
              '',
              toolCall: AgentToolCall.fromRaw(
                id: 'c_ok',
                name: 'read_file',
                arguments: {'path': '${dir.path}/app.dart'},
              )!,
            );
            yield LlmStreamEvent.diagnostics(
              finishReason: 'tool_calls',
              malformedEventCount: 0,
            );
          },
          (msgs) async* {
            for (final r in msgs.last.toolResults) {
              observedToolResults.add('${r.toolCallId}:${r.isError}:${r.content}');
            }
            yield LlmStreamEvent(
              'text',
              'Findings: app.dart prints ok. Note: .env was blocked.',
            );
            yield LlmStreamEvent.diagnostics(
              finishReason: 'stop',
              malformedEventCount: 0,
            );
          },
        ]),
      );

      final report = await subagent.run(task: 'Inspect app.dart and check .env');
      expect(report.isError, isFalse);
      expect(bashExecuted, isFalse);
      expect(report.content, contains('Explore report'));
      expect(report.content, contains('app.dart prints ok'));
      expect(report.content, isNot(contains('topsecret')));
      expect(
        observedToolResults.any(
          (line) =>
              line.startsWith('c_write_bash:true:') &&
              line.contains('read-only commands'),
        ),
        isTrue,
      );
      expect(
        observedToolResults.any(
          (line) =>
              line.startsWith('c_env:true:') && line.contains('blocked'),
        ),
        isTrue,
      );
    });

    test('truncates oversized explore reports and offloads full copy to outputStore', () async {
      final dir = await Directory.systemTemp.createTemp('ssterm-explore-big-');
      addTearDown(() => dir.delete(recursive: true));
      final store = AgentOutputStore(directory: dir, sessionId: 's1');

      final subagent = AgentExploreSubagent(
        outputStore: store,
        maxReturnChars: 600,
        modelFactory: (_) => _SubagentScriptModel([
          (_) async* {
            yield LlmStreamEvent('text', 'EVIDENCE_HEAD\n${'A' * 3000}\nEVIDENCE_TAIL');
            yield LlmStreamEvent.diagnostics(
              finishReason: 'stop',
              malformedEventCount: 0,
            );
          },
        ]),
      );

      final report = await subagent.run(task: 'Produce verbose evidence');
      expect(report.isError, isFalse);
      expect(report.content.length, lessThan(900));
      expect(report.content, contains('explore report truncated'));
      final idMatch = RegExp(r'id=(out-[a-f0-9]+)').firstMatch(report.content);
      expect(idMatch, isNotNull);
      final found = await store.search(idMatch!.group(1)!, pattern: 'EVIDENCE_TAIL');
      expect(found, contains('EVIDENCE_TAIL'));
    });

    test('AgentConcurrencyLimiter caps simultaneous executions', () async {
      final limiter = AgentConcurrencyLimiter(2);
      var current = 0;
      var maxObserved = 0;
      await Future.wait(
        List.generate(
          6,
          (_) => limiter.run(() async {
            current++;
            if (current > maxObserved) maxObserved = current;
            await Future<void>.delayed(const Duration(milliseconds: 20));
            current--;
          }),
        ),
      );
      expect(maxObserved, 2);
    });
  });
}
