import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../utils/app_dir.dart';
import 'agent_utf8_page.dart';

/// Opaque reference to bounded command output stored locally for one session.
class AgentOutputReference {
  const AgentOutputReference({
    required this.id,
    required this.originalBytes,
    required this.storedBytes,
    required this.truncated,
    required this.preview,
  });

  final String id;
  final int originalBytes;
  final int storedBytes;
  final bool truncated;
  final String preview;
}

class AgentOutputPage {
  const AgentOutputPage({
    required this.content,
    required this.nextOffset,
    required this.storedBytes,
  });

  final String content;
  final int nextOffset;
  final int storedBytes;
  bool get hasMore => nextOffset < storedBytes;
}

/// Bounded output artifacts. The public API accepts only opaque ids, never
/// paths, which keeps the model and UI from reading arbitrary local files.
class AgentOutputStore {
  AgentOutputStore({
    this.directory,
    required this.sessionId,
    this.maxArtifactBytes = 256 * 1024,
    this.maxSessionBytes = 2 * 1024 * 1024,
    this.maxReadBytes = 8 * 1024,
  }) : assert(maxArtifactBytes > 0),
       assert(maxSessionBytes >= maxArtifactBytes),
       assert(maxReadBytes > 0);

  final Directory? directory;
  final String sessionId;
  final int maxArtifactBytes;
  final int maxSessionBytes;
  final int maxReadBytes;
  int? _storedBytes;
  bool _dirRestricted = false;
  int _saveSeq = 0;

  Future<AgentOutputReference> save(String output) async {
    final bytes = utf8.encode(output);
    final stored = bytes.length > maxArtifactBytes
        ? bytes.sublist(
            0,
            AgentUtf8Page.decode(
              bytes.sublist(0, maxArtifactBytes),
              hasMore: true,
            ).consumed,
          )
        : bytes;
    final root = await _directory();
    await root.create(recursive: true);
    if (!_dirRestricted) {
      await _restrictPermissions(root.path, '700');
      _dirRestricted = true;
    }
    var used = await _currentStoredBytes();
    if (used + stored.length > maxSessionBytes) {
      used = await _evictOldest(root, neededBytes: stored.length, currentUsed: used);
    }
    final id = _newId();
    final target = File('${root.path}/$id.bin');
    await target.writeAsBytes(stored, flush: true);
    await _restrictPermissions(target.path, '600');
    _storedBytes = used + stored.length;
    return AgentOutputReference(
      id: id,
      originalBytes: bytes.length,
      storedBytes: stored.length,
      truncated: stored.length < bytes.length,
      preview: _preview(stored),
    );
  }

  /// Evicts oldest artifact files (FIFO by modification time / filename) until
  /// [neededBytes] fits within [maxSessionBytes].
  Future<int> _evictOldest(
    Directory root, {
    required int neededBytes,
    required int currentUsed,
  }) async {
    final pattern = RegExp(r'^out-[a-f0-9]+\.bin$');
    final entries = <({File file, DateTime modified, int size})>[];
    if (await root.exists()) {
      await for (final entity in root.list(followLinks: false)) {
        if (entity is File && pattern.hasMatch(entity.uri.pathSegments.last)) {
          try {
            final stat = await entity.stat();
            entries.add((
              file: entity,
              modified: stat.modified,
              size: stat.size,
            ));
          } catch (_) {}
        }
      }
    }
    entries.sort((a, b) {
      final byTime = a.modified.compareTo(b.modified);
      return byTime != 0 ? byTime : a.file.path.compareTo(b.file.path);
    });
    var used = currentUsed;
    for (final entry in entries) {
      if (used + neededBytes <= maxSessionBytes) break;
      try {
        await entry.file.delete();
        used = max(0, used - entry.size);
      } catch (_) {}
    }
    return used;
  }

  /// Searches a stored output artifact by literal or regular expression,
  /// returning line-numbered matches bounded to 8 KB / [maxMatches].
  Future<String> search(
    String id, {
    required String pattern,
    bool ignoreCase = false,
    bool regex = false,
    int maxMatches = 50,
  }) async {
    if (!RegExp(r'^out-[a-f0-9]+$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'must be an opaque artifact id');
    }
    if (pattern.isEmpty) throw ArgumentError('Search pattern is empty.');
    final target = File('${(await _directory()).path}/$id.bin');
    if (!await target.exists()) {
      throw StateError('Agent output artifact missing');
    }
    final re = regex ? RegExp(pattern, caseSensitive: !ignoreCase) : null;
    final needle = ignoreCase ? pattern.toLowerCase() : pattern;
    final content = utf8.decode(await target.readAsBytes(), allowMalformed: true);
    final lines = const LineSplitter().convert(content);
    final matches = <String>[];
    const maxResultBytes = 8 * 1024;
    var resultBytes = 0;
    var hitLimit = false;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final matched = re != null
          ? re.hasMatch(line)
          : (ignoreCase ? line.toLowerCase() : line).contains(needle);
      if (!matched) continue;
      final clipped = line.length <= 500 ? line : '${line.substring(0, 499)}…';
      final rendered = '${i + 1}: $clipped';
      final size = utf8.encode(rendered).length + 1;
      if (matches.length >= maxMatches || resultBytes + size > maxResultBytes) {
        hitLimit = true;
        break;
      }
      matches.add(rendered);
      resultBytes += size;
    }
    final status = hitLimit
        ? 'Match/output limit reached.'
        : 'Scanned ${lines.length} line(s).';
    return '[Search output $id: ${matches.length} match(es)]\n'
        '${matches.isEmpty ? '(none)' : matches.join('\n')}\n$status';
  }

  Future<String> read(
    String id, {
    required int offset,
    required int maxBytes,
  }) async => (await readPage(id, offset: offset, maxBytes: maxBytes)).content;

  Future<AgentOutputPage> readPage(
    String id, {
    required int offset,
    required int maxBytes,
  }) async {
    if (!RegExp(r'^out-[a-f0-9]+$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'must be an opaque artifact id');
    }
    if (offset < 0 || maxBytes <= 0 || maxBytes > maxReadBytes) {
      throw ArgumentError('Invalid artifact read range');
    }
    final target = File('${(await _directory()).path}/$id.bin');
    if (!await target.exists()) {
      throw StateError('Agent output artifact missing');
    }
    final bytes = await target.readAsBytes();
    if (offset >= bytes.length) {
      return AgentOutputPage(
        content: '',
        nextOffset: bytes.length,
        storedBytes: bytes.length,
      );
    }
    final end = min(bytes.length, offset + maxBytes);
    final decoded = AgentUtf8Page.decode(
      bytes.sublist(offset, end),
      hasMore: end < bytes.length,
    );
    return AgentOutputPage(
      content: decoded.text,
      nextOffset: offset + decoded.consumed,
      storedBytes: bytes.length,
    );
  }

  /// Removes artifacts belonging to this session without touching unrelated
  /// files in an overridden test or host directory.
  Future<void> clear() async {
    final root = await _directory();
    if (!await root.exists()) return;
    final pattern = RegExp(r'^out-[a-f0-9]+\.bin$');
    await for (final entry in root.list(followLinks: false)) {
      if (entry is File && pattern.hasMatch(entry.uri.pathSegments.last)) {
        await entry.delete();
      }
    }
    _storedBytes = 0;
  }

  Future<int> _currentStoredBytes() async {
    final known = _storedBytes;
    if (known != null) return known;
    final root = await _directory();
    if (!await root.exists()) return _storedBytes = 0;
    var total = 0;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is File &&
          RegExp(r'/out-[a-f0-9]+\.bin$').hasMatch(entry.path)) {
        total += await entry.length();
      }
    }
    return _storedBytes = total;
  }

  Future<Directory> _directory() async {
    final override = directory;
    if (override != null) return override;
    final data = await appDataDir();
    return Directory('${data.path}/agent-output/$sessionId');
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
      // The app must remain usable on filesystems without POSIX permissions.
    }
  }

  String _newId() {
    final seq = (++_saveSeq).toRadixString(16).padLeft(4, '0');
    final random = Random.secure();
    final suffix = List<int>.generate(
      10,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return 'out-$seq$suffix';
  }

  String _preview(List<int> bytes) {
    const previewBytes = 2048;
    if (bytes.length <= previewBytes) {
      return utf8.decode(bytes, allowMalformed: true);
    }
    // Leave room for the elision marker so the preview itself stays near the
    // advertised 2 KB token-friendly budget.
    const headBytes = 960;
    const tailBytes = 960;
    return '${utf8.decode(bytes.sublist(0, headBytes), allowMalformed: true)}\n'
        '… [${bytes.length - headBytes - tailBytes} artifact bytes elided] …\n'
        '${utf8.decode(bytes.sublist(bytes.length - tailBytes), allowMalformed: true)}';
  }
}
