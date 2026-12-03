import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/models/connect_result.dart';
import 'package:ssterm/models/ssh_host.dart';
import 'package:ssterm/services/command_readonly.dart';
import 'package:ssterm/services/file_backup_service.dart';
import 'package:ssterm/services/file_write_service.dart';
import 'package:ssterm/services/ssh_connection.dart';

/// Live check of the read-only classifier and the pre-write backup against a
/// real SSH host. Everything happens inside one random directory under /tmp,
/// removed at the end. Enable with SSTERM_LIVE_SSH_ALIAS (an ssh_config Host)
/// plus SSTERM_LIVE_SSH_HOST / _USER / _PORT for the SFTP connection.
void main() {
  final alias = Platform.environment['SSTERM_LIVE_SSH_ALIAS'];
  final host = Platform.environment['SSTERM_LIVE_SSH_HOST'];
  final user = Platform.environment['SSTERM_LIVE_SSH_USER'];
  final port = int.tryParse(Platform.environment['SSTERM_LIVE_SSH_PORT'] ?? '');
  final enabled = alias != null && host != null && user != null && port != null;

  late String dir;

  Future<String> ssh(String command) async {
    final r = await Process.run('ssh', [
      '-o',
      'BatchMode=yes',
      '-o',
      'ConnectTimeout=15',
      alias!,
      command,
    ]);
    return '${r.stdout}${r.stderr}'.trimRight();
  }

  Future<void> reset() async {
    await ssh(
      'rm -rf $dir && mkdir -p $dir/logs && cd $dir && '
      "printf 'alpha\\nbeta\\ngamma\\n' > a.txt && "
      "printf 'one\\ntwo\\n' > b.txt && "
      "printf 'ERROR x\\nINFO y\\n' > logs/app.log",
    );
  }

  /// Names, sizes, modes, mtimes and content hashes of everything in [dir].
  Future<String> snapshot() => ssh(
    "cd $dir && find . -printf '%p %s %m %T@\\n' | sort && "
    'find . -type f -exec md5sum {} + | sort',
  );

  setUpAll(() async {
    if (!enabled) return;
    final rand = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    dir = '/tmp/ssterm-live-$rand';
    expect(dir, startsWith('/tmp/ssterm-live-'));
  });

  tearDownAll(() async {
    if (!enabled) return;
    if (dir.startsWith('/tmp/ssterm-live-') && dir.length > 20) {
      await ssh('rm -rf $dir');
      expect(await ssh('ls -d $dir 2>&1'), contains('No such file'));
    }
  });

  // Commands the classifier must accept; run for real against the fixture.
  const readOnly = [
    'ls -la',
    'ls -la logs',
    'cat a.txt',
    'cat a.txt b.txt | sort | uniq -c',
    'head -n 1 a.txt && tail -n 1 b.txt',
    'wc -l a.txt b.txt logs/app.log',
    'grep -rn ERROR . 2>/dev/null',
    "sed -n '2,3p' a.txt",
    "awk '{print \$1}' b.txt",
    'find . -name "*.txt" -type f',
    'find . -newer a.txt',
    'stat a.txt',
    'file a.txt',
    'du -sh .',
    'df -h /tmp',
    'ps aux | head -5',
    'uname -a && uptime && whoami && id',
    'free -m',
    'date +%s',
    'echo hello; printf "%s\\n" world',
    'test -f a.txt && echo present',
    'cd logs && ls && pwd',
    'cat a.txt 2>&1 | tr a-z A-Z',
    'sort -r b.txt | cut -c1-2',
    'diff a.txt b.txt',
    'md5sum a.txt',
    'ss -tln | head -3',
    'systemctl status ssh --no-pager',
    'journalctl -n 3 --no-pager',
    'git status',
  ];

  // Mutations the classifier must refuse; each really does change the tree.
  const mutating = [
    'mv a.txt moved.txt',
    "sed -i 's/alpha/ALPHA/' a.txt",
    'echo hi > created.txt',
    'echo hi >> a.txt',
    'touch fresh.txt',
    'mkdir newdir',
    'cp a.txt copy.txt',
    'rm b.txt',
    'find . -name b.txt -delete',
    'sort -o sorted.txt b.txt',
    'cat a.txt | tee teed.txt',
    'chmod 600 a.txt',
    'ln -s a.txt link.txt',
    'truncate -s 0 a.txt',
  ];

  test(
    'every command the classifier accepts leaves the host unchanged',
    () async {
      await reset();
      for (final command in readOnly) {
        expect(
          CommandReadOnly.isReadOnly(command),
          isTrue,
          reason: 'classifier should accept: $command',
        );
      }
      final before = await snapshot();
      expect(before, contains('a.txt'));
      for (final command in readOnly) {
        await ssh('cd $dir && $command');
        final after = await snapshot();
        expect(after, before, reason: 'changed the fixture: $command');
      }
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'every command the classifier refuses really changes the host',
    () async {
      for (final command in mutating) {
        expect(
          CommandReadOnly.isReadOnly(command),
          isFalse,
          reason: 'classifier should refuse: $command',
        );
        await reset();
        final before = await snapshot();
        await ssh('cd $dir && $command');
        final after = await snapshot();
        expect(after, isNot(before), reason: 'no visible effect: $command');
      }
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'SFTP overwrite stores a faithful backup and honours the mtime guard',
    () async {
      await reset();
      final result = await connectSshHost(
        SshHost(alias: 'live-eval', hostname: host!, port: port!, user: user!),
        mode: ConnectMode.sftp,
        verifyHostKey: (_, _) async => true,
      );
      addTearDown(() => result.client.close());
      final adapter = SftpFileSystemAdapter(
        sftp: result.sftp,
        label: 'ssh: live-eval',
      );
      final backups = await Directory.systemTemp.createTemp('ssterm-bak-');
      addTearDown(() => backups.delete(recursive: true));
      final service = FileBackupService(root: backups);
      final path = '$dir/a.txt';

      final original = await ssh('cat $path');
      expect(original, 'alpha\nbeta\ngamma');

      // 1. Normal approved overwrite: backup first, then commit.
      final preview = await adapter.preview(path);
      expect(preview.exists, isTrue);
      final backup = await service.backup(
        adapterLabel: adapter.label,
        path: preview.resolvedPath,
        exists: preview.exists,
        readCurrent: () => adapter.readContent(path),
      );
      expect(backup.path, isNotNull);
      final written = await adapter.commit(
        path,
        'alpha\nBETA\ngamma\n',
        expectedMtime: preview.mtime,
      );
      expect(written.created, isFalse);
      expect(await ssh('cat $path'), 'alpha\nBETA\ngamma');
      expect(
        File(backup.path!).readAsStringSync(),
        '$original\n',
        reason: 'backup must equal the pre-write content byte for byte',
      );

      // 2. A concurrent edit between preview and commit is refused.
      final stale = await adapter.preview(path);
      await Future<void>.delayed(const Duration(seconds: 2));
      await ssh("printf 'changed elsewhere\\n' > $path");
      await expectLater(
        adapter.commit(path, 'overwrite attempt\n', expectedMtime: stale.mtime),
        throwsA(
          isA<FileWriteException>().having(
            (e) => e.kind,
            'kind',
            FileWriteErrorKind.mtimeMismatch,
          ),
        ),
      );
      expect(await ssh('cat $path'), 'changed elsewhere');

      // 3. New file: nothing to back up, still created.
      final fresh = await adapter.preview('$dir/new.txt');
      expect(fresh.exists, isFalse);
      final none = await service.backup(
        adapterLabel: adapter.label,
        path: fresh.resolvedPath,
        exists: fresh.exists,
        readCurrent: () => adapter.readContent('$dir/new.txt'),
      );
      expect(none.path, isNull);
      final created = await adapter.commit('$dir/new.txt', 'hello\n');
      expect(created.created, isTrue);
      expect(jsonEncode(await ssh('cat $dir/new.txt')), '"hello"');
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
