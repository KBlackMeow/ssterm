import 'dart:io';

import '../utils/app_dir.dart';

/// Structured 5-section working memory for a single Agent task.
///
/// Complementary to `update_plan`: `update_plan` tracks checklist steps while
/// [AgentTaskNotes] records durable facts (goal, verified findings, ruled-out
/// dead ends, key files/artifacts, and next step) in a private local file
/// under `~/.ssterm/agent-notes/<sessionId>/<taskId>.md` so neither local nor
/// SSH project workspaces are polluted and no write-approval dialog is triggered.
class AgentTaskNotesDocument {
  const AgentTaskNotesDocument({
    this.goal = '',
    this.verifiedFindings = '',
    this.ruledOut = '',
    this.keyFiles = '',
    this.nextStep = '',
  });

  final String goal;
  final String verifiedFindings;
  final String ruledOut;
  final String keyFiles;
  final String nextStep;

  bool get isEmpty =>
      goal.isEmpty &&
      verifiedFindings.isEmpty &&
      ruledOut.isEmpty &&
      keyFiles.isEmpty &&
      nextStep.isEmpty;

  AgentTaskNotesDocument merge({
    String? goal,
    String? verifiedFindings,
    String? ruledOut,
    String? keyFiles,
    String? nextStep,
  }) => AgentTaskNotesDocument(
    goal: _pick(goal, this.goal),
    verifiedFindings: _pick(verifiedFindings, this.verifiedFindings),
    ruledOut: _pick(ruledOut, this.ruledOut),
    keyFiles: _pick(keyFiles, this.keyFiles),
    nextStep: _pick(nextStep, this.nextStep),
  );

  static String _pick(String? incoming, String current) {
    if (incoming == null) return current;
    final trimmed = incoming.trim();
    return trimmed.isEmpty ? current : trimmed;
  }

  /// Renders the canonical 5-section markdown saved to disk and re-injected
  /// into model context after compaction or every 5 turns.
  String toMarkdown() {
    final buf = StringBuffer();
    void writeSection(String title, String body) {
      if (buf.isNotEmpty) buf.writeln();
      buf
        ..writeln('## $title')
        ..writeln(body.isEmpty ? '(none yet)' : body);
    }

    writeSection('Goal', goal);
    writeSection('Verified Findings', verifiedFindings);
    writeSection('Ruled-out Dead Ends', ruledOut);
    writeSection('Key Files & Artifacts', keyFiles);
    writeSection('Next Step', nextStep);
    return buf.toString().trimRight();
  }

  /// Wraps the markdown in an inert `<task_notes>` block for tail re-injection.
  String toContextBlock() => '<task_notes>\n${toMarkdown()}\n</task_notes>';
}

/// Task-isolated single-file working memory store (`<sessionId>/<taskId>.md`).
class AgentTaskNotesStore {
  AgentTaskNotesStore({
    required this.sessionId,
    required this.taskId,
    this.directory,
  });

  final String sessionId;
  final String taskId;
  final Directory? directory;

  AgentTaskNotesDocument _current = const AgentTaskNotesDocument();
  bool _hasWritten = false;
  bool _dirRestricted = false;

  AgentTaskNotesDocument get current => _current;
  bool get hasNotes => _hasWritten && !_current.isEmpty;

  static String _sanitizeId(String raw) {
    final clean = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return clean.isEmpty ? 'task' : clean;
  }

  Future<File> resolveFile() async {
    final root = directory != null
        ? Directory('${directory!.path}/${_sanitizeId(sessionId)}')
        : Directory(
            '${(await appDataDir()).path}/agent-notes/${_sanitizeId(sessionId)}',
          );
    return File('${root.path}/${_sanitizeId(taskId)}.md');
  }

  /// Merges non-empty sections into the task's working memory and persists
  /// atomically to disk.
  Future<AgentTaskNotesDocument> update({
    String? goal,
    String? verifiedFindings,
    String? ruledOut,
    String? keyFiles,
    String? nextStep,
  }) async {
    final next = _current.merge(
      goal: goal,
      verifiedFindings: verifiedFindings,
      ruledOut: ruledOut,
      keyFiles: keyFiles,
      nextStep: nextStep,
    );
    _current = next;
    _hasWritten = !next.isEmpty;
    if (_hasWritten) {
      await _persist(next.toMarkdown());
    }
    return next;
  }

  Future<String?> readRaw() async {
    final file = await resolveFile();
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  Future<void> clear() async {
    _current = const AgentTaskNotesDocument();
    _hasWritten = false;
    final file = await resolveFile();
    if (await file.exists()) {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  Future<void> _persist(String markdown) async {
    final file = await resolveFile();
    await file.parent.create(recursive: true);
    if (!_dirRestricted) {
      await _chmod('700', file.parent.path);
      _dirRestricted = true;
    }
    final temp = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await temp.writeAsString('$markdown\n', flush: true);
      await _chmod('600', temp.path);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) {
        try {
          await temp.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _chmod(String mode, String path) async {
    if (Platform.isWindows) return;
    try {
      await Process.run('chmod', [mode, path]);
    } catch (_) {}
  }
}
