import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/agent_context_budget.dart';
import 'package:ssterm/services/agent_model.dart';
import 'package:ssterm/services/agent_output_store.dart';
import 'package:ssterm/services/agent_provider_tools.dart';
import 'package:ssterm/services/agent_read_tools.dart';
import 'package:ssterm/services/agent_runner.dart';
import 'package:ssterm/services/agent_tool_batch.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/agent_tool_registry.dart';
import 'package:ssterm/services/file_write_service.dart';
import 'package:ssterm/services/llm_service.dart';

Map<String, Object?> _minimalArgsFor(
  AgentToolDefinition def, {
  required String sampleFile,
  required String sampleDir,
  required String sampleArtifactId,
}) {
  final args = <String, Object?>{};
  for (final entry in def.parameters.entries) {
    if (!entry.value.required) continue;
    final key = entry.key;
    final param = entry.value;
    if (key == 'path') {
      args[key] = def.name == 'list_dir' ? sampleDir : sampleFile;
    } else if (key == 'id') {
      args[key] = sampleArtifactId;
    } else if (key == 'pattern') {
      args[key] = def.name == 'glob_files' ? '*.txt' : 'line';
    } else if (key == 'options') {
      args[key] = [
        {'label': 'A', 'description': 'Choice A'},
      ];
    } else if (key == 'steps') {
      args[key] = [
        {'step': 'Step 1', 'status': 'in_progress'},
      ];
    } else if (param.enumValues != null && param.enumValues!.isNotEmpty) {
      args[key] = param.enumValues!.first;
    } else {
      args[key] = switch (param.type) {
        'string' => 'sample',
        'integer' => 0,
        'boolean' => false,
        'array' => const <Object?>[],
        'object' => const <String, Object?>{},
        _ => 'sample',
      };
    }
  }
  return args;
}

class _SingleTurnModel implements AgentModel {
  _SingleTurnModel(this.calls);
  final List<AgentToolCall> calls;
  var _turns = 0;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) async* {
    _turns++;
    if (_turns == 1) {
      for (final call in calls) {
        yield LlmStreamEvent('tool_call', '', toolCall: call);
      }
      yield LlmStreamEvent.diagnostics(
        finishReason: 'tool_calls',
        malformedEventCount: 0,
      );
      return;
    }
    yield LlmStreamEvent('text', 'Done.');
    yield LlmStreamEvent.diagnostics(
      finishReason: 'stop',
      malformedEventCount: 0,
    );
  }

  @override
  Future<String?> summarize(String prompt) async => null;

  @override
  void reset() {}

  @override
  void close() {}
}

void main() {
  final fullRegistry = AgentToolRegistry.build(
    webSearchEnabled: true,
    fileWriteEnabled: true,
    skillsEnabled: true,
    planEnabled: true,
    imageInputEnabled: true,
  );

  group('Tool contract alignment (Schema <-> Normalizer <-> Executor)', () {
    test(
      'every built-in tool accepts minimal required-only args and explicit optional nulls',
      () {
        for (final def in fullRegistry.definitions) {
          final minimal = _minimalArgsFor(
            def,
            sampleFile: '/tmp/sample.txt',
            sampleDir: '/tmp',
            sampleArtifactId: 'art_1',
          );
          final minimalCall = AgentToolCall.fromRaw(
            id: 'call_${def.name}_min',
            name: def.name,
            arguments: minimal,
          )!;
          expect(
            AgentToolBatch.rejectionReason([minimalCall], fullRegistry),
            isNull,
            reason: '${def.name} rejected minimal required-only args',
          );

          final withNullOptionals = <String, Object?>{
            ...minimal,
            for (final entry in def.parameters.entries)
              if (!entry.value.required) entry.key: null,
          };
          final nullCall = AgentToolCall.fromRaw(
            id: 'call_${def.name}_nulls',
            name: def.name,
            arguments: withNullOptionals,
          )!;
          expect(
            AgentToolBatch.rejectionReason([nullCall], fullRegistry),
            isNull,
            reason: '${def.name} rejected optional parameters set to null',
          );

          final normalized = fullRegistry.normalizeToolCall(nullCall);
          for (final entry in def.parameters.entries) {
            if (!entry.value.required) {
              if (entry.value.defaultValue != null) {
                expect(
                  normalized.arguments[entry.key],
                  entry.value.defaultValue,
                  reason: '${def.name}.${entry.key} should receive defaultValue',
                );
              } else {
                expect(
                  normalized.arguments.containsKey(entry.key),
                  isFalse,
                  reason:
                      '${def.name}.${entry.key} null optional should be stripped',
                );
              }
            }
          }
        }
      },
    );

    test(
      'every read tool executes cleanly with only its schema-required arguments',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'ssterm-tool-contract-',
        );
        try {
          final sampleFile = '${root.path}/sample.txt';
          await File(sampleFile).writeAsString('line 1\nline 2\nline 3\n');
          final store = AgentOutputStore(directory: root, sessionId: 's1');
          final ref = await store.save('line 1\nline 2\n');
          final reader = AgentReadTools(
            outputStore: store,
            fileSystem: LocalFileSystemAdapter(cwdProvider: () => root.path),
          );

          const readToolNames = [
            'read_file',
            'grep_file',
            'read_output',
            'grep_output',
            'list_dir',
            'glob_files',
            'grep_dir',
          ];

          for (final name in readToolNames) {
            final def = fullRegistry.byName(name)!;
            final minimal = _minimalArgsFor(
              def,
              sampleFile: sampleFile,
              sampleDir: root.path,
              sampleArtifactId: ref.id,
            );
            final normalizedCall = fullRegistry.normalizeToolCall(
              AgentToolCall.fromRaw(
                id: 'call_$name',
                name: name,
                arguments: minimal,
              )!,
            );
            final result = await reader.execute(
              normalizedCall.name,
              normalizedCall.arguments,
            );
            expect(
              result.isError,
              isFalse,
              reason:
                  '$name failed with minimal required args ($minimal): ${result.content}',
            );
          }
        } finally {
          await root.delete(recursive: true);
        }
      },
    );

    test(
      'read_file handles omitted offset/start_line, end_line-only, null optionals, and oversized max_bytes',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'ssterm-read-defaults-',
        );
        try {
          final path = '${root.path}/notes.txt';
          await File(path).writeAsString('alpha\nbeta\ngamma\ndelta\n');
          final reader = AgentReadTools(
            outputStore: AgentOutputStore(directory: root, sessionId: 's1'),
            fileSystem: LocalFileSystemAdapter(cwdProvider: () => root.path),
            maxReadBytes: 8192,
          );

          final pathOnly = await reader.execute('read_file', {'path': path});
          expect(pathOnly.isError, isFalse);
          expect(pathOnly.content, contains('alpha'));
          expect(pathOnly.content, contains('bytes 0-'));

          final nullOffset = await reader.execute('read_file', {
            'path': path,
            'offset': null,
            'start_line': null,
          });
          expect(nullOffset.isError, isFalse);
          expect(nullOffset.content, contains('alpha'));

          final endLineOnly = await reader.execute('read_file', {
            'path': path,
            'end_line': 2,
          });
          expect(endLineOnly.isError, isFalse);
          expect(endLineOnly.content, contains('1: alpha'));
          expect(endLineOnly.content, contains('2: beta'));
          expect(endLineOnly.content, isNot(contains('3: gamma')));

          final oversizedMaxBytes = await reader.execute('read_file', {
            'path': path,
            'max_bytes': 999999,
          });
          expect(oversizedMaxBytes.isError, isFalse);
          expect(oversizedMaxBytes.content, contains('alpha'));
        } finally {
          await root.delete(recursive: true);
        }
      },
    );

    test(
      'normalizer safely coerces whole doubles and numeric/bool strings while rejecting invalid values',
      () {
        final readDef = fullRegistry.byName('read_file')!;
        final coerced = readDef.normalizeArguments({
          'path': 'a.txt',
          'offset': 0.0,
          'max_bytes': '1024',
        });
        expect(coerced['offset'], 0);
        expect(coerced['max_bytes'], 1024);

        final grepDef = fullRegistry.byName('grep_file')!;
        final coercedBool = grepDef.normalizeArguments({
          'path': 'a.txt',
          'pattern': 'foo',
          'ignore_case': 'true',
          'regex': 'FALSE',
        });
        expect(coercedBool['ignore_case'], isTrue);
        expect(coercedBool['regex'], isFalse);

        // Fractional doubles and non-numeric strings must still fail validation.
        expect(
          AgentToolBatch.rejectionReason([
            AgentToolCall.fromRaw(
              id: 'bad_float',
              name: 'read_file',
              arguments: {'path': 'a.txt', 'offset': 1.5},
            )!,
          ], fullRegistry),
          contains('Invalid type for offset'),
        );
        expect(
          AgentToolBatch.rejectionReason([
            AgentToolCall.fromRaw(
              id: 'bad_str',
              name: 'read_file',
              arguments: {'path': 'a.txt', 'offset': 'not-a-number'},
            )!,
          ], fullRegistry),
          contains('Invalid type for offset'),
        );
      },
    );

    test(
      'OpenAI strict=true is only emitted when required covers every property',
      () {
        final openAi = AgentProviderTools.openAiTools(fullRegistry.definitions);
        for (final entry in openAi) {
          final fn = entry['function'] as Map<String, Object?>;
          final strict = fn['strict'] as bool;
          final params = fn['parameters'] as Map<String, Object?>;
          final props =
              (params['properties'] as Map<String, Object?>?) ?? const {};
          final required =
              (params['required'] as List<Object?>?)?.cast<String>().toSet() ??
              const <String>{};

          if (strict) {
            expect(
              params['additionalProperties'],
              isFalse,
              reason: '${fn['name']} strict=true requires additionalProperties:false',
            );
            expect(
              required,
              containsAll(props.keys),
              reason:
                  '${fn['name']} has strict=true but optional keys ${props.keys.where((k) => !required.contains(k))}',
            );
          }
        }
        // Verify concrete expectations: all-required bash is strict, optional-bearing read_file is non-strict.
        final byName = {
          for (final entry in openAi)
            (entry['function'] as Map)['name']: entry['function'] as Map,
        };
        expect(byName['bash']!['strict'], isTrue);
        expect(byName['write_file']!['strict'], isTrue);
        expect(byName['read_file']!['strict'], isFalse);
        expect(byName['grep_file']!['strict'], isFalse);
        expect(byName['edit_file']!['strict'], isFalse);
      },
    );

    test(
      'AgentRunner normalizes tool calls with optional nulls and whole doubles end-to-end',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'ssterm-runner-norm-',
        );
        try {
          final path = '${root.path}/hello.txt';
          await File(path).writeAsString('hello world\n');
          final reader = AgentReadTools(
            outputStore: AgentOutputStore(directory: root, sessionId: 's1'),
            fileSystem: LocalFileSystemAdapter(cwdProvider: () => root.path),
          );
          final history = AgentConversationHistory()
            ..add(
              const AgentConversationItem.text(
                role: 'user',
                content: 'Read hello.txt',
              ),
            );
          final rawArgs = <String, Object?>{
            'path': path,
            'offset': null,
            'max_bytes': 12.0,
          };
          final runner = AgentRunner(
            history: history,
            model: _SingleTurnModel([
              AgentToolCall.fromRaw(
                id: 'call_read',
                name: 'read_file',
                arguments: rawArgs,
              )!,
            ]),
            registry: () => fullRegistry,
            contextBudget: AgentContextBudget.forContextWindow(128000),
            executeTool: (call, _) async {
              final res = await reader.execute(call.name, call.arguments);
              return AgentToolExecution.completed(
                AgentToolResult(
                  toolCallId: call.id,
                  content: res.content,
                  isError: res.isError,
                ),
              );
            },
          );

          await runner.run();

          expect(runner.state, AgentRunState.completed);
          final toolResultItem = history.firstWhere(
            (item) => item.toolResults.isNotEmpty,
          );
          expect(toolResultItem.toolResults.single.isError, isFalse);
          expect(toolResultItem.toolResults.single.content, contains('hello'));
          final toolCallItem = history.firstWhere(
            (item) => item.toolCalls.isNotEmpty,
          );
          expect(toolCallItem.toolCalls.single.providerArguments, rawArgs);
          expect(
            toolCallItem.toolCalls.single.arguments.containsKey('offset'),
            isFalse,
          );
          expect(toolCallItem.toolCalls.single.arguments['max_bytes'], 12);
        } finally {
          await root.delete(recursive: true);
        }
      },
    );
  });
}
