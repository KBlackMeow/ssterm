import 'dart:convert';

import 'agent_file_search.dart';
import 'agent_output_store.dart';
import 'agent_utf8_page.dart';
import 'agent_workspace_search.dart';
import 'file_write_service.dart';
import 'sensitive_path_policy.dart';

typedef SensitiveReadConfirmer =
    Future<bool> Function(String path, String reason);

class AgentReadResult {
  const AgentReadResult(this.content, {this.isError = false});

  final String content;
  final bool isError;
}

/// Executes bounded read-only tools independently of the chat panel.
class AgentReadTools {
  const AgentReadTools({
    required this.outputStore,
    this.fileSystem,
    this.confirmSensitiveRead,
    this.remoteExec,
    this.maxReadBytes = 8192,
  });

  final AgentOutputStore outputStore;
  final FileSystemAdapter? fileSystem;
  final SensitiveReadConfirmer? confirmSensitiveRead;
  final RemoteReadCommandRunner? remoteExec;

  /// Dynamic per-call read ceiling (8 KB–32 KB based on model context window).
  final int maxReadBytes;

  /// Computes a safe per-call file read ceiling from the active model's
  /// context window.
  static int maxReadBytesForContextWindow(int? contextWindowTokens) {
    if (contextWindowTokens == null || contextWindowTokens < 100000) {
      return 8192;
    }
    if (contextWindowTokens < 200000) return 16384;
    return 32768;
  }

  Future<AgentReadResult> execute(
    String name,
    Map<String, Object?> arguments,
  ) async {
    try {
      switch (name) {
        case 'read_output':
          final id = arguments['id'];
          final offset = arguments['offset'];
          if (id is! String || offset is! int) {
            throw ArgumentError('id and offset are required');
          }
          final page = await outputStore.readPage(
            id,
            offset: offset,
            maxBytes: _maxBytes(arguments, cap: outputStore.maxReadBytes),
          );
          return AgentReadResult(
            '[Output artifact $id bytes $offset-${page.nextOffset} '
            'of ${page.storedBytes}]\n${page.content}\n'
            '${page.hasMore ? 'Continue with offset=${page.nextOffset}.' : 'End of stored output.'}',
          );
        case 'grep_output':
          final id = arguments['id'];
          final pattern = arguments['pattern'];
          if (id is! String || pattern is! String) {
            throw ArgumentError('id and pattern are required');
          }
          return AgentReadResult(
            await outputStore.search(
              id,
              pattern: pattern,
              ignoreCase: arguments['ignore_case'] == true,
              regex: arguments['regex'] == true,
            ),
          );
        case 'read_file':
          final adapter = _availableFileSystem();
          final path = arguments['path'];
          if (path is! String) {
            throw ArgumentError('path is required');
          }
          final denied = await _checkSensitiveRead(name, path, adapter);
          if (denied != null) return denied;
          final startLine = arguments['start_line'];
          final endLine = arguments['end_line'];
          if (startLine != null || endLine != null) {
            if (startLine is! int || startLine < 1) {
              throw ArgumentError('start_line must be an integer >= 1');
            }
            if (endLine != null && (endLine is! int || endLine < startLine)) {
              throw ArgumentError('end_line must be an integer >= start_line');
            }
            return AgentReadResult(
              await _readLineRange(
                adapter,
                path,
                startLine: startLine,
                endLine: endLine as int?,
                byteCap: _maxBytes(arguments, cap: maxReadBytes),
              ),
            );
          }
          final offset = arguments['offset'];
          if (offset is! int) {
            throw ArgumentError('offset or start_line is required');
          }
          final chunk = await adapter.readRange(
            path,
            offset: offset,
            maxBytes: _maxBytes(arguments, cap: maxReadBytes),
          );
          final decoded = AgentUtf8Page.decode(
            chunk.bytes,
            hasMore: chunk.hasMore,
          );
          final nextOffset = chunk.offset + decoded.consumed;
          return AgentReadResult(
            '[File $path bytes ${chunk.offset}-$nextOffset '
            'of ${chunk.totalBytes}]\n'
            '${decoded.text}\n'
            '${nextOffset < chunk.totalBytes ? 'Continue with offset=$nextOffset.' : 'End of file.'}',
          );
        case 'grep_file':
          final adapter = _availableFileSystem();
          final path = arguments['path'];
          final pattern = arguments['pattern'];
          if (path is! String || pattern is! String) {
            throw ArgumentError('path and pattern are required');
          }
          final denied = await _checkSensitiveRead(name, path, adapter);
          if (denied != null) return denied;
          return AgentReadResult(
            await AgentFileSearch.search(
              adapter: adapter,
              path: path,
              pattern: pattern,
              ignoreCase: arguments['ignore_case'] == true,
              regex: arguments['regex'] == true,
              startOffset: arguments['offset'] is int
                  ? arguments['offset'] as int
                  : 0,
            ),
          );
        case 'list_dir':
          final adapter = _availableFileSystem();
          final path = arguments['path'];
          if (path is! String || path.trim().isEmpty) {
            throw ArgumentError('path is required');
          }
          final denied = await _checkSensitiveRead(name, path, adapter);
          if (denied != null) return denied;
          return AgentReadResult(
            await AgentWorkspaceSearch.listDir(
              adapter: adapter,
              path: path,
              maxEntries: arguments['max_entries'] is int
                  ? arguments['max_entries'] as int
                  : 200,
              includeHidden: arguments['include_hidden'] == true,
            ),
          );
        case 'glob_files':
          final adapter = _availableFileSystem();
          final pattern = arguments['pattern'];
          if (pattern is! String || pattern.trim().isEmpty) {
            throw ArgumentError('pattern is required');
          }
          final path = arguments['path'] as String?;
          if (path != null && path.trim().isNotEmpty) {
            final denied = await _checkSensitiveRead(name, path, adapter);
            if (denied != null) return denied;
          }
          return AgentReadResult(
            await AgentWorkspaceSearch.globFiles(
              adapter: adapter,
              pattern: pattern,
              path: path,
              maxResults: arguments['max_results'] is int
                  ? arguments['max_results'] as int
                  : 200,
              remoteExec: remoteExec,
            ),
          );
        case 'grep_dir':
          final adapter = _availableFileSystem();
          final pattern = arguments['pattern'];
          if (pattern is! String || pattern.isEmpty) {
            throw ArgumentError('pattern is required');
          }
          final path = arguments['path'] as String?;
          if (path != null && path.trim().isNotEmpty) {
            final denied = await _checkSensitiveRead(name, path, adapter);
            if (denied != null) return denied;
          }
          return AgentReadResult(
            await AgentWorkspaceSearch.grepDir(
              adapter: adapter,
              pattern: pattern,
              path: path,
              glob: arguments['glob'] as String?,
              ignoreCase: arguments['ignore_case'] == true,
              regex: arguments['regex'] == true,
              maxMatches: arguments['max_matches'] is int
                  ? arguments['max_matches'] as int
                  : 50,
              remoteExec: remoteExec,
            ),
          );
        default:
          throw ArgumentError('Unknown read tool: $name');
      }
    } catch (error) {
      return AgentReadResult('[$name failed] $error', isError: true);
    }
  }

  Future<String> _readLineRange(
    FileSystemAdapter adapter,
    String path, {
    required int startLine,
    int? endLine,
    required int byteCap,
  }) async {
    const maxScanBytes = 4 * 1024 * 1024;
    final out = <String>[];
    final lineBuf = <int>[];
    var currentLine = 1;
    var emittedBytes = 0;
    var offset = 0;
    var totalBytes = 0;
    var reachedCap = false;
    var lastEmittedLine = startLine - 1;

    void processLine() {
      if (currentLine >= startLine &&
          (endLine == null || currentLine <= endLine) &&
          !reachedCap) {
        final text = utf8.decode(lineBuf, allowMalformed: true);
        final rendered = '$currentLine: $text';
        final size = utf8.encode(rendered).length + 1;
        if (out.isNotEmpty && emittedBytes + size > byteCap) {
          reachedCap = true;
        } else {
          out.add(rendered);
          emittedBytes += size;
          lastEmittedLine = currentLine;
        }
      }
      lineBuf.clear();
      currentLine++;
    }

    await adapter.withSequentialReader(path, (read) async {
      while (offset < maxScanBytes && !reachedCap) {
        if (endLine != null && currentLine > endLine) break;
        final chunk = await read(offset, 32768);
        totalBytes = chunk.totalBytes;
        if (chunk.bytes.isEmpty) break;
        for (final byte in chunk.bytes) {
          if (byte == 10) {
            processLine();
            if (reachedCap || (endLine != null && currentLine > endLine)) break;
          } else if (lineBuf.length < 16384) {
            lineBuf.add(byte);
          }
        }
        offset = chunk.nextOffset;
        if (!chunk.hasMore) break;
      }
    });
    if (!reachedCap &&
        offset >= totalBytes &&
        lineBuf.isNotEmpty &&
        (endLine == null || currentLine <= endLine)) {
      processLine();
    }

    final hasMore =
        reachedCap ||
        (endLine != null && offset < totalBytes) ||
        (offset < totalBytes);
    final footer = reachedCap
        ? 'Byte cap reached; continue with start_line=${lastEmittedLine + 1}.'
        : hasMore
        ? 'Continue with start_line=${lastEmittedLine + 1}.'
        : 'End of file.';
    final rangeLabel = out.isEmpty
        ? 'lines $startLine-${endLine ?? startLine} (empty)'
        : 'lines $startLine-$lastEmittedLine';
    return '[File $path $rangeLabel]\n'
        '${out.isEmpty ? '(no lines in range)' : out.join('\n')}\n$footer';
  }

  Future<AgentReadResult?> _checkSensitiveRead(
    String toolName,
    String rawPath,
    FileSystemAdapter adapter,
  ) async {
    String? home;
    try {
      home = await adapter.homeDirectory();
    } catch (_) {
      home = null;
    }
    final candidate = _resolveForPolicy(
      rawPath,
      cwd: adapter.currentDirectory,
      home: home,
    );
    final verdict = SensitivePathPolicy.assessReadPath(
      candidate,
      homeDir: home,
    );
    if (verdict.isAllowed) return null;
    if (verdict.isBlocked) {
      return AgentReadResult(
        '[$toolName blocked] ${verdict.reason}',
        isError: true,
      );
    }
    final confirmer = confirmSensitiveRead;
    if (confirmer == null) {
      return AgentReadResult(
        '[$toolName blocked] ${verdict.reason}',
        isError: true,
      );
    }
    final approved = await confirmer(rawPath, verdict.reason!);
    if (!approved) {
      return AgentReadResult(
        '[$toolName rejected by user] ${verdict.reason}',
        isError: true,
      );
    }
    return null;
  }

  static String _resolveForPolicy(
    String rawPath, {
    String? cwd,
    String? home,
  }) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.startsWith('/') ||
        trimmed.startsWith('~') ||
        trimmed.startsWith(r'$HOME') ||
        RegExp(r'^[A-Za-z]:[/\\]').hasMatch(trimmed)) {
      return trimmed;
    }
    if (cwd != null && cwd.isNotEmpty) {
      return cwd.endsWith('/') || cwd.endsWith(r'\')
          ? '$cwd$trimmed'
          : '$cwd/$trimmed';
    }
    return trimmed;
  }

  FileSystemAdapter _availableFileSystem() {
    final adapter = fileSystem;
    if (adapter == null || !adapter.isAvailable) {
      throw StateError('The active file system is unavailable.');
    }
    return adapter;
  }

  int _maxBytes(Map<String, Object?> arguments, {required int cap}) {
    final value = arguments['max_bytes'];
    final effectiveCap = cap.clamp(4, 32768);
    final defaultBytes = effectiveCap >= 16384 ? 16384 : 4096;
    final requested = value is int ? value : defaultBytes;
    if (requested < 4 || requested > effectiveCap) {
      throw ArgumentError('max_bytes must be between 4 and $effectiveCap');
    }
    return requested;
  }
}
