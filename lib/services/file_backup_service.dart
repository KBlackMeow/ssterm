import 'dart:io';

import '../utils/app_dir.dart';
import 'file_write_service.dart';

/// Outcome of a pre-write backup. [path] is set when a copy was stored;
/// [skippedReason] is set when an existing file could not be copied. Both are
/// null when there was nothing to back up (the file does not exist yet).
class FileBackup {
  const FileBackup({this.path, this.skippedReason});
  final String? path;
  final String? skippedReason;

  /// Lines appended to the tool result so the model and the user both know
  /// where the previous version went.
  String? get envelopeLine {
    if (path != null) return 'backup: $path';
    if (skippedReason != null) return 'backup_skipped: $skippedReason';
    return null;
  }

  /// Short note for the chat card.
  String? get cardNote {
    if (path != null) return 'Previous version saved to $path';
    if (skippedReason != null) return 'No backup: $skippedReason';
    return null;
  }
}

/// Saves the previous version of a file on THIS machine before an Agent write
/// overwrites it. Copies live under `~/.ssterm/backups`, never next to the
/// target: directories such as `conf.d` or `cron.d` load every file in them,
/// so a `.bak` left beside a remote config could take effect.
class FileBackupService {
  FileBackupService({Directory? root, DateTime Function()? now, this.keep = 20})
    : _root = root,
      _now = now ?? DateTime.now;

  final Directory? _root;
  final DateTime Function() _now;

  /// Newest copies retained per target path.
  final int keep;

  Future<FileBackup> backup({
    required String adapterLabel,
    required String path,
    required bool exists,
    required Future<String> Function() readCurrent,
  }) async {
    if (!exists) return const FileBackup();
    try {
      final content = await readCurrent();
      final root = _root ?? Directory('${(await appDataDir()).path}/backups');
      await root.create(recursive: true);
      await _restrictPermissions(root.path, '700');
      final dir = Directory('${root.path}/${_safe(adapterLabel)}');
      await dir.create(recursive: true);
      await _restrictPermissions(dir.path, '700');
      final target = _safe(Uri.encodeComponent(path));
      final stamp = _stamp(_now());
      final file = File('${dir.path}/${stamp}__$target');
      await _restrictPermissions(file.path, '600', create: file);
      await file.writeAsString(content, flush: true);
      await _restrictPermissions(file.path, '600');
      await _prune(dir, target);
      return FileBackup(path: file.path);
    } on FileWriteException catch (e) {
      return FileBackup(skippedReason: e.message);
    } catch (e) {
      return FileBackup(skippedReason: '$e');
    }
  }

  Future<void> _prune(Directory dir, String target) async {
    final copies = <File>[
      await for (final entity in dir.list())
        if (entity is File && entity.path.endsWith('__$target')) entity,
    ]..sort((a, b) => b.path.compareTo(a.path));
    for (final stale in copies.skip(keep)) {
      try {
        await stale.delete();
      } catch (_) {}
    }
  }

  Future<void> _restrictPermissions(
    String path,
    String mode, {
    File? create,
  }) async {
    if (Platform.isWindows) return;
    try {
      if (create != null && !await create.exists()) await create.create();
      await Process.run('chmod', [mode, path]);
    } catch (_) {
      // Best-effort on filesystems without POSIX permissions.
    }
  }

  static String _safe(String value) {
    final cleaned = value.replaceAll(RegExp(r'[^A-Za-z0-9._%-]'), '_');
    return cleaned.length <= 150 ? cleaned : cleaned.substring(0, 150);
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}-'
        '${t.millisecond.toString().padLeft(3, '0')}';
  }
}
