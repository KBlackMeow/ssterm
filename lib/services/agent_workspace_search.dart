import 'dart:convert';
import 'dart:io';

import 'background_command_executor.dart';
import 'file_write_service.dart';
import 'sensitive_path_policy.dart';

/// Executes one bounded, non-interactive read-only shell command on a remote
/// SSH tab and returns raw stdout text (or null on failure).
typedef RemoteReadCommandRunner = Future<String?> Function(String command);

/// Workspace-level read-only exploration helpers (`list_dir`, `glob_files`,
/// `grep_dir`) supporting both local Dart filesystem traversal and bounded
/// remote SSH execution.
class AgentWorkspaceSearch {
  AgentWorkspaceSearch._();

  static const _ignoredDirs = {
    '.git',
    'node_modules',
    'build',
    '.dart_tool',
    'target',
    '.venv',
    '__pycache__',
    'Pods',
    'dist',
    '.gradle',
  };

  static const _maxWalkDepth = 12;
  static const _maxFileSizeForGrep = 1024 * 1024;
  static const _maxResultBytes = 8 * 1024;

  static Future<String> listDir({
    required FileSystemAdapter adapter,
    required String path,
    int maxEntries = 200,
    bool includeHidden = false,
  }) async {
    final cap = maxEntries.clamp(1, 500);
    final entries = await adapter.listDirectory(path);
    final filtered = entries
        .where((e) => includeHidden || !e.name.startsWith('.'))
        .toList();
    filtered.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    final shown = filtered.take(cap).toList(growable: false);
    final lines = <String>[
      for (final e in shown)
        e.isDirectory
            ? '[dir]  ${e.name}/'
            : '[file] ${e.name}${e.size == null ? '' : ' (${e.size} B)'}',
    ];
    final suffix = filtered.length > cap
        ? '\n… (${filtered.length - cap} more entries omitted)'
        : '';
    return '[Directory $path: ${filtered.length} entry(s)]\n'
        '${lines.isEmpty ? '(empty)' : lines.join('\n')}$suffix';
  }

  static Future<String> globFiles({
    required FileSystemAdapter adapter,
    required String pattern,
    String? path,
    int maxResults = 200,
    RemoteReadCommandRunner? remoteExec,
  }) async {
    if (pattern.trim().isEmpty) {
      throw ArgumentError('Glob pattern is empty.');
    }
    final cap = maxResults.clamp(1, 500);
    final rootPath = _effectiveRoot(adapter, path);

    if (adapter is SftpFileSystemAdapter) {
      return _globRemote(
        rootPath: rootPath,
        pattern: pattern,
        maxResults: cap,
        remoteExec: remoteExec,
      );
    }

    final dir = Directory(rootPath);
    if (!await dir.exists()) {
      throw FileWriteException(
        FileWriteErrorKind.io,
        'Directory does not exist: $rootPath',
      );
    }
    final home = await adapter.homeDirectory();
    final matcher = compileGlob(pattern);
    final matches = <String>[];
    var truncated = false;

    Future<void> walk(Directory current, String relPrefix, int depth) async {
      if (depth > _maxWalkDepth || truncated) return;
      List<FileSystemEntity> children;
      try {
        children = await current.list(followLinks: false).toList();
      } catch (_) {
        return;
      }
      children.sort((a, b) => a.path.compareTo(b.path));
      for (final entity in children) {
        if (truncated) return;
        final name = entity.path
            .replaceAll('\\', '/')
            .split('/')
            .lastWhere((s) => s.isNotEmpty, orElse: () => '');
        if (name.isEmpty) continue;
        final rel = relPrefix.isEmpty ? name : '$relPrefix/$name';
        if (entity is Directory) {
          if (_ignoredDirs.contains(name)) continue;
          await walk(entity, rel, depth + 1);
        } else if (entity is File) {
          if (!SensitivePathPolicy.assessReadPath(
            entity.path,
            homeDir: home,
          ).isAllowed) {
            continue;
          }
          if (matcher.hasMatch(rel) || matcher.hasMatch(name)) {
            if (matches.length >= cap) {
              truncated = true;
              return;
            }
            matches.add(rel);
          }
        }
      }
    }

    await walk(dir, '', 0);
    final status = truncated
        ? 'Result limit ($cap) reached; narrow path or pattern.'
        : 'Matched ${matches.length} file(s).';
    return '[Glob $rootPath pattern="$pattern": ${matches.length} match(es)]\n'
        '${matches.isEmpty ? '(none)' : matches.join('\n')}\n$status';
  }

  static Future<String> grepDir({
    required FileSystemAdapter adapter,
    required String pattern,
    String? path,
    String? glob,
    bool ignoreCase = false,
    bool regex = false,
    int maxMatches = 50,
    RemoteReadCommandRunner? remoteExec,
  }) async {
    if (pattern.isEmpty) throw ArgumentError('Search pattern is empty.');
    final cap = maxMatches.clamp(1, 200);
    final rootPath = _effectiveRoot(adapter, path);

    if (adapter is SftpFileSystemAdapter) {
      return _grepRemote(
        rootPath: rootPath,
        pattern: pattern,
        glob: glob,
        ignoreCase: ignoreCase,
        regex: regex,
        maxMatches: cap,
        remoteExec: remoteExec,
      );
    }

    final dir = Directory(rootPath);
    if (!await dir.exists()) {
      throw FileWriteException(
        FileWriteErrorKind.io,
        'Directory does not exist: $rootPath',
      );
    }
    final home = await adapter.homeDirectory();
    final globRe = glob != null && glob.trim().isNotEmpty
        ? compileGlob(glob.trim())
        : null;
    final compiledRe = regex
        ? RegExp(pattern, caseSensitive: !ignoreCase)
        : null;
    final needle = ignoreCase ? pattern.toLowerCase() : pattern;
    final matches = <String>[];
    var resultBytes = 0;
    var hitLimit = false;
    var filesScanned = 0;

    Future<void> walk(Directory current, String relPrefix, int depth) async {
      if (depth > _maxWalkDepth || hitLimit || filesScanned >= 2000) return;
      List<FileSystemEntity> children;
      try {
        children = await current.list(followLinks: false).toList();
      } catch (_) {
        return;
      }
      children.sort((a, b) => a.path.compareTo(b.path));
      for (final entity in children) {
        if (hitLimit || filesScanned >= 2000) return;
        final name = entity.path
            .replaceAll('\\', '/')
            .split('/')
            .lastWhere((s) => s.isNotEmpty, orElse: () => '');
        if (name.isEmpty) continue;
        final rel = relPrefix.isEmpty ? name : '$relPrefix/$name';
        if (entity is Directory) {
          if (_ignoredDirs.contains(name)) continue;
          await walk(entity, rel, depth + 1);
        } else if (entity is File) {
          if (globRe != null &&
              !globRe.hasMatch(rel) &&
              !globRe.hasMatch(name)) {
            continue;
          }
          if (!SensitivePathPolicy.assessReadPath(
            entity.path,
            homeDir: home,
          ).isAllowed) {
            continue;
          }
          filesScanned++;
          try {
            final len = await entity.length();
            if (len == 0 || len > _maxFileSizeForGrep) continue;
            final bytes = await entity.readAsBytes();
            if (_looksBinary(bytes)) continue;
            final lines = const LineSplitter().convert(
              utf8.decode(bytes, allowMalformed: true),
            );
            for (var i = 0; i < lines.length; i++) {
              final line = lines[i];
              final matched = compiledRe != null
                  ? compiledRe.hasMatch(line)
                  : (ignoreCase ? line.toLowerCase() : line).contains(needle);
              if (!matched) continue;
              final clipped = line.length <= 300
                  ? line
                  : '${line.substring(0, 299)}…';
              final rendered = '$rel:${i + 1}: $clipped';
              final size = utf8.encode(rendered).length + 1;
              if (matches.length >= cap ||
                  resultBytes + size > _maxResultBytes) {
                hitLimit = true;
                return;
              }
              matches.add(rendered);
              resultBytes += size;
            }
          } catch (_) {
            // Skip unreadable/permission-denied files.
          }
        }
      }
    }

    await walk(dir, '', 0);
    final status = hitLimit
        ? 'Match/output limit reached after scanning $filesScanned file(s).'
        : 'Scanned $filesScanned file(s).';
    return '[Grep $rootPath pattern="$pattern": ${matches.length} match(es)]\n'
        '${matches.isEmpty ? '(none)' : matches.join('\n')}\n$status';
  }

  static Future<String> _globRemote({
    required String rootPath,
    required String pattern,
    required int maxResults,
    required RemoteReadCommandRunner? remoteExec,
  }) async {
    if (remoteExec == null) {
      throw const FileWriteException(
        FileWriteErrorKind.notSupported,
        'Remote SSH glob requires an active SSH command executor.',
      );
    }
    final qRoot = BackgroundCommandExecutor.shellQuotePosix(rootPath);
    final basePattern = pattern.contains('/') ? pattern : pattern;
    final qName = BackgroundCommandExecutor.shellQuotePosix(
      basePattern.startsWith('**/') ? basePattern.substring(3) : basePattern,
    );
    final matchFlag = basePattern.contains('/') && !basePattern.startsWith('**/')
        ? '-path'
        : '-name';
    final cmd =
        'cd -- $qRoot && find . -maxdepth $_maxWalkDepth '
        r'\( -name .git -o -name node_modules -o -name build -o -name target -o -name .venv \) -prune '
        '-o -type f $matchFlag $qName -print | head -n ${maxResults + 1}';
    final raw = await remoteExec(cmd);
    if (raw == null) {
      throw const FileWriteException(
        FileWriteErrorKind.io,
        'Remote glob command did not return output.',
      );
    }
    final lines = _extractStdoutLines(raw)
        .map((l) => l.startsWith('./') ? l.substring(2) : l)
        .where((l) => l.isNotEmpty)
        .where((l) => SensitivePathPolicy.assessReadPath(l).isAllowed)
        .toList();
    final truncated = lines.length > maxResults;
    final shown = lines.take(maxResults).toList();
    return '[Glob $rootPath pattern="$pattern": ${shown.length} match(es)]\n'
        '${shown.isEmpty ? '(none)' : shown.join('\n')}\n'
        '${truncated ? 'Result limit ($maxResults) reached.' : 'Remote scan complete.'}';
  }

  static Future<String> _grepRemote({
    required String rootPath,
    required String pattern,
    required String? glob,
    required bool ignoreCase,
    required bool regex,
    required int maxMatches,
    required RemoteReadCommandRunner? remoteExec,
  }) async {
    if (remoteExec == null) {
      throw const FileWriteException(
        FileWriteErrorKind.notSupported,
        'Remote SSH directory grep requires an active SSH command executor.',
      );
    }
    final qRoot = BackgroundCommandExecutor.shellQuotePosix(rootPath);
    final qPat = BackgroundCommandExecutor.shellQuotePosix(pattern);
    final rgFlags = <String>[
      '--line-number',
      '--no-heading',
      '--color=never',
      if (!regex) '--fixed-strings',
      if (ignoreCase) '--ignore-case',
      if (glob != null && glob.trim().isNotEmpty) ...[
        '--glob',
        BackgroundCommandExecutor.shellQuotePosix(glob.trim()),
      ],
    ].join(' ');
    final grepFlags = <String>[
      '-rnI',
      '--exclude-dir=.git',
      '--exclude-dir=node_modules',
      '--exclude-dir=build',
      '--exclude-dir=target',
      if (!regex) '-F' else '-E',
      if (ignoreCase) '-i',
      if (glob != null && glob.trim().isNotEmpty)
        '--include=${BackgroundCommandExecutor.shellQuotePosix(glob.trim())}',
    ].join(' ');
    final cmd =
        'cd -- $qRoot && (if command -v rg >/dev/null 2>&1; then '
        'rg $rgFlags -- $qPat .; '
        'else grep $grepFlags -- $qPat .; fi) | head -n ${maxMatches + 1}';
    final raw = await remoteExec(cmd);
    if (raw == null) {
      throw const FileWriteException(
        FileWriteErrorKind.io,
        'Remote grep command did not return output.',
      );
    }
    final lines = _extractStdoutLines(raw)
        .where((l) => l.isNotEmpty)
        .where((l) {
          final colon = l.indexOf(':');
          final candidatePath = colon > 0 ? l.substring(0, colon) : l;
          return SensitivePathPolicy.assessReadPath(candidatePath).isAllowed;
        })
        .toList();
    final truncated = lines.length > maxMatches;
    final shown = lines.take(maxMatches).toList();
    return '[Grep $rootPath pattern="$pattern": ${shown.length} match(es)]\n'
        '${shown.isEmpty ? '(none)' : shown.join('\n')}\n'
        '${truncated ? 'Match limit ($maxMatches) reached.' : 'Remote scan complete.'}';
  }

  static List<String> _extractStdoutLines(String raw) {
    final all = const LineSplitter().convert(raw);
    if (all.isEmpty) return const [];
    if (all.first != '[stdout]') return all;
    final out = <String>[];
    for (var i = 1; i < all.length; i++) {
      final line = all[i];
      if (line == '[stderr]' || line.startsWith('[ssterm background]')) break;
      out.add(line);
    }
    return out;
  }

  /// Compiles a POSIX-like glob (`*`, `**`, `?`) into a RegExp.
  static RegExp compileGlob(String glob) {
    final normalized = glob.replaceAll('\\', '/');
    final buf = StringBuffer('^');
    for (var i = 0; i < normalized.length; i++) {
      final c = normalized[i];
      if (c == '*') {
        if (i + 1 < normalized.length && normalized[i + 1] == '*') {
          i++;
          if (i + 1 < normalized.length && normalized[i + 1] == '/') {
            i++;
            buf.write('(?:.*/)?');
          } else {
            buf.write('.*');
          }
        } else {
          buf.write('[^/]*');
        }
      } else if (c == '?') {
        buf.write('[^/]');
      } else if (r'\.+^$()[]{}|'.contains(c)) {
        buf.write('\\$c');
      } else {
        buf.write(c);
      }
    }
    buf.write(r'$');
    return RegExp(buf.toString());
  }

  static String _effectiveRoot(FileSystemAdapter adapter, String? path) {
    final trimmed = path?.trim();
    if (trimmed != null && trimmed.isNotEmpty && trimmed != '.') {
      if (trimmed.startsWith('/') ||
          trimmed.startsWith('~') ||
          RegExp(r'^[A-Za-z]:[/\\]').hasMatch(trimmed)) {
        return trimmed;
      }
      final cwd = adapter.currentDirectory;
      if (cwd != null && cwd.isNotEmpty) {
        return cwd.endsWith('/') || cwd.endsWith(r'\')
            ? '$cwd$trimmed'
            : '$cwd/$trimmed';
      }
      return trimmed;
    }
    final cwd = adapter.currentDirectory;
    if (cwd != null && cwd.isNotEmpty) return cwd;
    throw const FileWriteException(
      FileWriteErrorKind.invalidPath,
      'Working directory is unknown; provide an explicit directory path.',
    );
  }

  static bool _looksBinary(List<int> bytes) {
    final sample = bytes.length < 512 ? bytes.length : 512;
    for (var i = 0; i < sample; i++) {
      if (bytes[i] == 0) return true;
    }
    return false;
  }
}
