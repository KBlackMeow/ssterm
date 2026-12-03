import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/services/file_backup_service.dart';
import 'package:ssterm/services/file_write_service.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('ssterm-backup-test-');
  });
  tearDown(() => root.delete(recursive: true));

  test('stores the previous content under the backup root', () async {
    final service = FileBackupService(root: root);
    final backup = await service.backup(
      adapterLabel: 'ssh: prod-db',
      path: '/etc/nginx/nginx.conf',
      exists: true,
      readCurrent: () async => 'worker_processes 1;\n',
    );
    expect(backup.path, isNotNull);
    expect(backup.path!.startsWith(root.path), isTrue);
    expect(File(backup.path!).readAsStringSync(), 'worker_processes 1;\n');
    expect(backup.envelopeLine, 'backup: ${backup.path}');
    expect(backup.cardNote, contains(backup.path!));
  });

  test('does nothing when the target does not exist yet', () async {
    var read = false;
    final backup = await FileBackupService(root: root).backup(
      adapterLabel: 'local',
      path: '/tmp/new.txt',
      exists: false,
      readCurrent: () async {
        read = true;
        return '';
      },
    );
    expect(read, isFalse);
    expect(backup.path, isNull);
    expect(backup.envelopeLine, isNull);
    expect(root.listSync(), isEmpty);
  });

  test(
    'reports why a backup was skipped instead of failing the write',
    () async {
      final backup = await FileBackupService(root: root).backup(
        adapterLabel: 'local',
        path: '/var/log/huge.log',
        exists: true,
        readCurrent: () async => throw const FileWriteException(
          FileWriteErrorKind.tooLarge,
          'File exceeds 4 MB',
        ),
      );
      expect(backup.path, isNull);
      expect(backup.envelopeLine, 'backup_skipped: File exceeds 4 MB');
    },
  );

  test('path and label cannot escape the backup root', () async {
    final backup = await FileBackupService(root: root).backup(
      adapterLabel: '../../evil',
      path: '/a/../../../etc/passwd',
      exists: true,
      readCurrent: () async => 'x',
    );
    expect(File(backup.path!).parent.parent.path, root.path);
    expect(backup.path!.contains('..${Platform.pathSeparator}'), isFalse);
  });

  test('keeps only the newest copies per target path', () async {
    var tick = DateTime(2026, 12, 3, 10);
    final service = FileBackupService(
      root: root,
      keep: 3,
      now: () => tick = tick.add(const Duration(seconds: 1)),
    );
    final paths = <String>[];
    for (var i = 0; i < 5; i++) {
      final b = await service.backup(
        adapterLabel: 'local',
        path: '/etc/app.conf',
        exists: true,
        readCurrent: () async => 'v$i',
      );
      paths.add(b.path!);
    }
    await service.backup(
      adapterLabel: 'local',
      path: '/etc/other.conf',
      exists: true,
      readCurrent: () async => 'other',
    );
    expect(paths.take(2).every((p) => !File(p).existsSync()), isTrue);
    expect(paths.skip(2).every((p) => File(p).existsSync()), isTrue);
    expect(File(paths.last).readAsStringSync(), 'v4');
    final remaining = Directory('${root.path}/local').listSync();
    expect(remaining, hasLength(4)); // 3 app.conf + 1 other.conf
  });

  test('success envelopes carry the backup line', () {
    const result = FileWriteResult(
      resolvedPath: '/etc/a',
      bytesWritten: 3,
      created: false,
    );
    expect(
      FileWriteService.formatSuccessForLlm(result, backupLine: 'backup: /b/x'),
      endsWith('\nbackup: /b/x'),
    );
    expect(
      FileWriteService.formatSuccessForLlm(result),
      isNot(contains('backup')),
    );
  });
}
