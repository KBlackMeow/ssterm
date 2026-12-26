import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/agent_session_read_tools.dart';
import 'package:ssterm/services/agent_session_registry.dart';
import 'package:ssterm/services/agent_session_store.dart';
import 'package:ssterm/services/agent_tool_contract.dart';
import 'package:ssterm/services/agent_tool_registry.dart';

void main() {
  late Directory tempDir;
  late AgentSessionRegistry registry;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('ssterm_sessions_test_');
    registry = AgentSessionRegistry(
      indexFile: File('${tempDir.path}/index.json'),
    );
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<void> saveSnapshot(
    String sessionId,
    List<AgentConversationItem> history, {
    List<Map<String, String>> plan = const [],
  }) async {
    final store = AgentSessionStore(
      file: await registry.snapshotFile(sessionId),
      sessionId: sessionId,
    );
    await store.save(
      AgentSessionSnapshot.fromHistory(
        sessionId: sessionId,
        history: history,
        plan: plan,
      ),
    );
  }

  test(
    'listAll returns idle and active sessions while excluding current session',
    () async {
      final leaseA = await registry.createAndAcquire(
        sessionId: 'session-aaa',
        title: 'Configure nginx reverse proxy',
      );
      final leaseB = await registry.createAndAcquire(
        sessionId: 'session-bbb',
        title: 'Debug Rust FFI crash',
      );
      await leaseA.release(); // session-aaa is idle, session-bbb stays active

      final all = await registry.listAll(excludeSessionId: 'session-current');
      expect(all.map((s) => s.session.id), ['session-bbb', 'session-aaa']);
      expect(all[0].inUse, isTrue);
      expect(all[1].inUse, isFalse);

      final filtered = await registry.listAll(
        excludeSessionId: 'session-bbb',
        query: 'nginx',
      );
      expect(filtered, hasLength(1));
      expect(filtered.single.session.id, 'session-aaa');

      await leaseB.release();
    },
  );

  test(
    'searchSessions finds matches across title, messages, plan, and tools',
    () async {
      final leaseA = await registry.createAndAcquire(
        sessionId: 'session-nginx',
        title: 'Fix 502 error',
      );
      await saveSnapshot(
        'session-nginx',
        [
          AgentConversationItem.text(
            role: 'user',
            content: 'Getting 502 bad gateway on /api',
          ),
          AgentConversationItem.text(
            role: 'assistant',
            content: 'Updated upstream keepalive timeout in nginx.conf.',
          ),
        ],
        plan: [
          {'step': 'Reload systemd nginx service', 'status': 'completed'},
        ],
      );

      final leaseB = await registry.createAndAcquire(
        sessionId: 'session-current',
        title: 'Current tab',
      );

      // Even while session-nginx is still leased (active in another tab),
      // searchSessions can find its persisted experience.
      final byContent = await registry.searchSessions(
        'keepalive',
        excludeSessionId: 'session-current',
      );
      expect(byContent, hasLength(1));
      expect(byContent.single.session.id, 'session-nginx');
      expect(byContent.single.inUse, isTrue);
      expect(byContent.single.source, 'message:assistant');
      expect(byContent.single.snippet, contains('keepalive'));

      final byPlan = await registry.searchSessions(
        'systemd',
        excludeSessionId: 'session-current',
      );
      expect(byPlan, hasLength(1));
      expect(byPlan.single.source, 'plan');

      // Current session is excluded from search.
      final excluded = await registry.searchSessions(
        'Current tab',
        excludeSessionId: 'session-current',
      );
      expect(excluded, isEmpty);

      await leaseA.release();
      await leaseB.release();
    },
  );

  test(
    'AgentSessionReadTools enforces isolation, validation, pagination, and caps',
    () async {
      final lease = await registry.createAndAcquire(
        sessionId: 'session-other',
        title: 'Past deployment notes',
      );
      await saveSnapshot('session-other', [
        AgentConversationItem.text(role: 'user', content: 'Deploy step 1'),
        AgentConversationItem.text(role: 'assistant', content: 'Done step 1'),
        AgentConversationItem.text(role: 'user', content: 'Deploy step 2'),
        AgentConversationItem.text(role: 'assistant', content: 'Done step 2'),
      ]);

      final tools = AgentSessionReadTools(
        registry: registry,
        currentSessionId: 'session-self',
        maxChars: 500,
      );

      // list_sessions works read-only.
      final listed = await tools.execute('list_sessions', const {});
      expect(listed.isError, isFalse);
      expect(listed.content, contains('session-other'));
      expect(listed.content, contains('active in another tab'));

      // search_sessions works read-only.
      final searched = await tools.execute('search_sessions', {
        'query': 'step 2',
      });
      expect(searched.isError, isFalse);
      expect(searched.content, contains('session-other'));

      // read_session paginates cleanly.
      final page1 = await tools.execute('read_session', {
        'session_id': 'session-other',
        'offset': 0,
        'limit': 2,
      });
      expect(page1.isError, isFalse);
      expect(page1.content, contains('Deploy step 1'));
      expect(page1.content, contains('offset=2'));

      // Rejects reading current session.
      final selfRead = await tools.execute('read_session', {
        'session_id': 'session-self',
      });
      expect(selfRead.isError, isTrue);

      // Rejects path traversal session_id.
      final badId = await tools.execute('read_session', {
        'session_id': '../secret',
      });
      expect(badId.isError, isTrue);

      // Registry exposes the 3 new tools.
      final reg = AgentToolRegistry.build();
      expect(reg.byName('list_sessions'), isNotNull);
      expect(reg.byName('search_sessions'), isNotNull);
      expect(reg.byName('read_session'), isNotNull);

      await lease.release();
    },
  );
}
