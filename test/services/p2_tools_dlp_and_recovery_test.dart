import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/models/agent_config.dart';
import 'package:ssterm/services/agent_output_store.dart';
import 'package:ssterm/services/agent_read_tools.dart';
import 'package:ssterm/services/agent_repeat_guard.dart';
import 'package:ssterm/services/agent_session_store.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/agent_tool_registry.dart';
import 'package:ssterm/services/file_write_service.dart';
import 'package:ssterm/services/secret_redactor.dart';

void main() {
  group('P2.1 Exploration toolset and dynamic read limits', () {
    late Directory root;
    late AgentOutputStore store;
    late AgentReadTools tools;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('ssterm-p2-tools-');
      Directory('${root.path}/src').createSync(recursive: true);
      Directory('${root.path}/.git').createSync(recursive: true);
      File('${root.path}/.git/config').writeAsStringSync('needle_in_git\n');
      File('${root.path}/.env').writeAsStringSync('API_KEY=needle_in_env\n');
      File('${root.path}/src/app.dart').writeAsStringSync(
        'line1\nline2 needle_alpha\nline3\nline4 needle_beta\nline5\n',
      );
      File('${root.path}/src/util.dart').writeAsStringSync(
        'helper needle_alpha\n',
      );
      File('${root.path}/README.md').writeAsStringSync('# Docs\n');

      store = AgentOutputStore(directory: root, sessionId: 'p2');
      tools = AgentReadTools(
        outputStore: store,
        fileSystem: LocalFileSystemAdapter(
          homeOverride: root.path,
          cwdProvider: () => root.path,
        ),
        maxReadBytes: AgentReadTools.maxReadBytesForContextWindow(200000),
      );
    });

    tearDown(() => root.delete(recursive: true));

    test('read_file supports 1-based line ranges and dynamic 32KB ceiling', () async {
      expect(AgentReadTools.maxReadBytesForContextWindow(32000), 8192);
      expect(AgentReadTools.maxReadBytesForContextWindow(128000), 16384);
      expect(AgentReadTools.maxReadBytesForContextWindow(200000), 32768);

      final res = await tools.execute('read_file', {
        'path': '${root.path}/src/app.dart',
        'start_line': 2,
        'end_line': 4,
      });
      expect(res.isError, isFalse);
      expect(res.content, contains('2: line2 needle_alpha'));
      expect(res.content, contains('4: line4 needle_beta'));
      expect(res.content, isNot(contains('1: line1')));
      expect(res.content, isNot(contains('5: line5')));
    });

    test('grep_file supports regex and start offset', () async {
      final res = await tools.execute('grep_file', {
        'path': '${root.path}/src/app.dart',
        'pattern': r'needle_(alpha|beta)',
        'regex': true,
      });
      expect(res.isError, isFalse);
      expect(res.content, contains('2: line2 needle_alpha'));
      expect(res.content, contains('4: line4 needle_beta'));
    });

    test('grep_output searches stored artifacts without paging', () async {
      final ref = await store.save('ok\nERROR: disk full\nok\nWARN: retry\n');
      final res = await tools.execute('grep_output', {
        'id': ref.id,
        'pattern': r'ERROR|WARN',
        'regex': true,
      });
      expect(res.isError, isFalse);
      expect(res.content, contains('2: ERROR: disk full'));
      expect(res.content, contains('4: WARN: retry'));
    });

    test('list_dir, glob_files, and grep_dir skip ignored dirs and sensitive files', () async {
      final list = await tools.execute('list_dir', {'path': root.path});
      expect(list.isError, isFalse);
      expect(list.content, contains('[dir]  src/'));
      expect(list.content, contains('[file] README.md'));

      final glob = await tools.execute('glob_files', {
        'pattern': '**/*.dart',
        'path': root.path,
      });
      expect(glob.isError, isFalse);
      expect(glob.content, contains('src/app.dart'));
      expect(glob.content, contains('src/util.dart'));
      expect(glob.content, isNot(contains('.env')));

      final grep = await tools.execute('grep_dir', {
        'pattern': 'needle_',
        'path': root.path,
        'glob': '*.dart',
      });
      expect(grep.isError, isFalse);
      expect(grep.content, contains('src/app.dart:2:'));
      expect(grep.content, contains('src/util.dart:1:'));
      expect(grep.content, isNot(contains('needle_in_git')));
      expect(grep.content, isNot(contains('needle_in_env')));
    });

    test('AgentToolRegistry advertises all new exploration tools', () {
      final registry = AgentToolRegistry.build();
      expect(
        registry.names,
        containsAll([
          'read_file',
          'grep_file',
          'read_output',
          'grep_output',
          'list_dir',
          'glob_files',
          'grep_dir',
        ]),
      );
    });
  });

  group('P2.2 Repeat guard oscillation and timestamp normalization', () {
    test('detects A -> B -> A -> B two-step oscillation loops', () {
      final guard = AgentRepeatGuard();
      final callA = AgentToolCall.fromRaw(
        id: 'a',
        name: 'bash',
        arguments: const {'command': 'cmd-a'},
      )!;
      final callB = AgentToolCall.fromRaw(
        id: 'b',
        name: 'bash',
        arguments: const {'command': 'cmd-b'},
      )!;
      const resA = AgentToolResult(
        toolCallId: 'a',
        content: '2026-12-10T10:00:01Z fail-a',
        isError: true,
      );
      const resB = AgentToolResult(
        toolCallId: 'b',
        content: '2026-12-10T10:00:02Z fail-b',
        isError: true,
      );

      expect(guard.record(callA, resA), AgentRepeatVerdict.proceed);
      expect(guard.record(callB, resB), AgentRepeatVerdict.proceed);
      expect(
        guard.record(
          callA,
          const AgentToolResult(
            toolCallId: 'a2',
            content: '2026-12-10T10:00:03Z fail-a',
            isError: true,
          ),
        ),
        AgentRepeatVerdict.proceed,
      );
      expect(
        guard.record(
          callB,
          const AgentToolResult(
            toolCallId: 'b2',
            content: '2026-12-10T10:00:04Z fail-b',
            isError: true,
          ),
        ),
        AgentRepeatVerdict.warn,
      );
      expect(
        guard.record(
          callA,
          const AgentToolResult(
            toolCallId: 'a3',
            content: '2026-12-10T10:00:05Z fail-a',
            isError: true,
          ),
        ),
        AgentRepeatVerdict.warn,
      );
      expect(
        guard.record(
          callB,
          const AgentToolResult(
            toolCallId: 'b3',
            content: '2026-12-10T10:00:06Z fail-b',
            isError: true,
          ),
        ),
        AgentRepeatVerdict.stop,
      );
    });
  });

  group('P2.3 SecretRedactor DLP and AgentConfig toggle', () {
    test('redacts high-confidence secrets while keeping normal output intact', () {
      const sample = '''
Normal log line: service started on port 8080
OPENAI=sk-proj-1234567890abcdefghijklmnop
ANTHROPIC=sk-ant-api03-1234567890abcdefghij
GH=ghp_1234567890abcdefghij1234567890
AWS=AKIAIOSFODNN7EXAMPLE
AUTH=Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload.sig
DB=postgres://admin:supersecret@db.internal:5432/prod
-----BEGIN RSA PRIVATE KEY-----
MIIEowIBAAKCAQEAtestkeymaterial
-----END RSA PRIVATE KEY-----
''';
      final redacted = SecretRedactor.redact(sample);
      expect(redacted, contains('Normal log line: service started on port 8080'));
      expect(redacted, contains('[REDACTED:OPENAI_KEY]'));
      expect(redacted, contains('[REDACTED:ANTHROPIC_KEY]'));
      expect(redacted, contains('[REDACTED:GITHUB_TOKEN]'));
      expect(redacted, contains('[REDACTED:AWS_KEY]'));
      expect(redacted, contains('Bearer [REDACTED:TOKEN]'));
      expect(redacted, contains('postgres://[REDACTED:CREDENTIALS]@db.internal:5432/prod'));
      expect(redacted, contains('[REDACTED:PRIVATE_KEY]'));
      expect(redacted, isNot(contains('supersecret')));
      expect(redacted, isNot(contains('MIIEowIBAAKCAQEAtestkeymaterial')));
    });

    test('AgentConfig.dlpRedactionEnabled defaults true and round-trips JSON', () {
      expect(AgentConfig().dlpRedactionEnabled, isTrue);
      expect(AgentConfig.fromJson({}).dlpRedactionEnabled, isTrue);
      final off = AgentConfig().copyWith(dlpRedactionEnabled: false);
      expect(AgentConfig.fromJson(off.toJson()).dlpRedactionEnabled, isFalse);
    });
  });

  group('P2.4 Inert session snapshot with tool summaries and plan', () {
    test('persists and restores redacted tool history and plan checklist', () {
      final call = AgentToolCall.fromRaw(
        id: 'c1',
        name: 'bash',
        arguments: const {'command': 'curl -H "Authorization: Bearer abcdefghijklmnopqrstuvwxyz1234" https://api.example'},
      )!;
      final history = AgentConversationHistory()
        ..add(const AgentConversationItem.text(role: 'user', content: 'Check API'))
        ..add(AgentConversationItem.assistantToolCalls([call]))
        ..add(
          AgentConversationItem.toolResults(const [
            AgentToolResult(toolCallId: 'c1', content: '200 OK'),
          ]),
        )
        ..add(const AgentConversationItem.text(role: 'assistant', content: 'API is healthy.'));

      final snapshot = AgentSessionSnapshot.fromHistory(
        sessionId: 's1',
        history: history,
        plan: const [
          {'step': 'Check API', 'status': 'completed'},
          {'step': 'Verify logs', 'status': 'in_progress'},
        ],
      );

      final roundTripped = AgentSessionSnapshot.fromJson(snapshot.toJson());
      expect(roundTripped.plan, hasLength(2));
      expect(roundTripped.toolHistory, hasLength(1));
      expect(roundTripped.toolHistory.single, contains('bash:'));
      expect(roundTripped.toolHistory.single, contains('[REDACTED:TOKEN]'));
      expect(
        roundTripped.toolHistory.single,
        isNot(contains('abcdefghijklmnopqrstuvwxyz1234')),
      );

      final block = roundTripped.restoredStateBlock();
      expect(block, isNotNull);
      expect(block, contains('<restored_session_state>'));
      expect(block, contains('[in_progress] Verify logs'));
      expect(block, contains('bash:'));
    });
  });
}
