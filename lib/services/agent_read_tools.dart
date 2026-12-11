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
          final offset = _optionalInt(arguments, 'offset') ?? 0;
          if (id is! String) {
            throw ArgumentError('id is required');
          }
          if (offset < 0) {
            throw ArgumentError('offset must be >= 0');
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
              ignoreCase: _optionalBool(arguments, 'ignore_case'),
              regex: _optionalBool(arguments, 'regex'),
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
          final rawStartLine = arguments['start_line'];
          final rawEndLine = arguments['end_line'];
          if (rawStartLine != null || rawEndLine != null) {
            final startLine = rawStartLine == null
                ? 1
                : _optionalInt(arguments, 'start_line');
            if (startLine == null || startLine < 1) {
              throw ArgumentError('start_line must be an integer >= 1');
            }
            final endLine = rawEndLine == null
                ? null
                : _optionalInt(arguments, 'end_line');
            if (rawEndLine != null && (endLine == null || endLine < startLine)) {
              throw ArgumentError('end_line must be an integer >= start_line');
            }
            return AgentReadResult(
              await _readLineRange(
                adapter,
                path,
                startLine: startLine,
                endLine: endLine,
                byteCap: _maxBytes(arguments, cap: maxReadBytes),
              ),
            );
          }
          final rawOffset = arguments['offset'];
          final offset = rawOffset == null ? 0 : _optionalInt(arguments, 'offset');
          if (offset == null || offset < 0) {
            throw ArgumentError('offset must be a non-negative integer');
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
              ignoreCase: _optionalBool(arguments, 'ignore_case'),
              regex: _optionalBool(arguments, 'regex'),
              startOffset: _optionalInt(arguments, 'offset') ?? 0,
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
              maxEntries: _optionalInt(arguments, 'max_entries') ?? 200,
              includeHidden: _optionalBool(arguments, 'include_hidden'),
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
              maxResults: _optionalInt(arguments, 'max_results') ?? 200,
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
              ignoreCase: _optionalBool(arguments, 'ignore_case'),
              regex: _optionalBool(arguments, 'regex'),
              maxMatches: _optionalInt(arguments, 'max_matches') ?? 50,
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
    final effectiveCap = cap.clamp(4, 32768);
    final defaultBytes = effectiveCap >= 16384 ? 16384 : 4096;
    final raw = arguments['max_bytes'];
    if (raw == null) return defaultBytes;
    final requested = _optionalInt(arguments, 'max_bytes');
    if (requested == null || requested < 1) {
      throw ArgumentError('max_bytes must be a positive integer');
    }
    return requested.clamp(4, effectiveCap);
  }

  static int? _optionalInt(Map<String, Object?> arguments, String key) {
    final value = arguments[key];
    if (value is int) return value;
    if (value is double &&
        value.isFinite &&
        value == value.truncateToDouble()) {
      return value.toInt();
    }
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static bool _optionalBool(Map<String, Object?> arguments, String key) {
    final value = arguments[key];
    if (value is bool) return value;
    if (value is String) return value.trim().toLowerCase() == 'true';
    return false;
  }
}
