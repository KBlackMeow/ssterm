import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('main view owns one background-only Agent overlay', () {
    final source = File('lib/app/main_views.dart').readAsStringSync();
    expect('AiAssistantOverlay('.allMatches(source), hasLength(1));
    expect(source, contains('_executeAgentCommand'));

    final overlayStart = source.indexOf('Widget _buildAgentOverlay(');
    final overlayEnd = source.indexOf(
      '\n  Widget _buildPrimaryContent(',
      overlayStart,
    );
    expect(overlayStart, isNonNegative);
    expect(overlayEnd, greaterThan(overlayStart));
    final overlayWiring = source.substring(overlayStart, overlayEnd);
    final visibleTerminalCallbacks = [
      ['on', 'Insert', ':'].join(),
      ['on', 'Execute', ':'].join(),
      ['on', 'GetShellIntegrationActive', ':'].join(),
      ['on', 'TerminalLockChanged', ':'].join(),
      ['tab', '.', 'terminal', '!', '.', 'paste'].join(),
      ['_execute', 'OnTab'].join(),
    ];
    for (final callback in visibleTerminalCallbacks) {
      expect(overlayWiring, isNot(contains(callback)), reason: callback);
    }

    final panel = File(
      'lib/widgets/ai_assistant_panel.dart',
    ).readAsStringSync();
    for (final callback in visibleTerminalCallbacks.take(4)) {
      expect(panel, isNot(contains(callback)), reason: callback);
    }

    final host = File('lib/app/main_ssh.dart').readAsStringSync();
    expect(host, contains('tab.isAgentExecutionCancelled'));
    expect(host, contains('tab.applyAgentCommandResult(result)'));
  });

  test('Agent header exposes the existing clear-chat action', () {
    final panel = File(
      'lib/widgets/ai_assistant_panel.dart',
    ).readAsStringSync();
    final content = File(
      'lib/widgets/ai_assistant_panel_content.dart',
    ).readAsStringSync();
    final widgets = File(
      'lib/widgets/ai_assistant_panel_widgets.dart',
    ).readAsStringSync();

    expect(panel, contains('onClear: _clearChat'));
    expect(content, contains('required this.onClear'));
    expect(content, contains('onClear: onClear'));
    expect(widgets, contains('final VoidCallback onClear'));
    expect(widgets, contains("message: 'Clear conversation'"));
  });

  test('Git Bash file tools normalize the shell cwd for host I/O', () {
    final source = File('lib/app/main_views.dart').readAsStringSync();

    expect(source, contains('pathNormalizer:'));
    expect(source, contains('nativePathForLocalShell(shell, path)'));
  });

  test('local OSC 7 cwd updates the Agent execution context', () {
    final source = File('lib/app/main_local.dart').readAsStringSync();

    final start = source.indexOf('void noteLocalCwd(String path)');
    final wiring = 'onWorkingDirectoryChange: noteLocalCwd,';
    final end = source.indexOf(wiring, start) + wiring.length;
    final localCwdUpdate = source.substring(start, end);
    expect(localCwdUpdate, contains('tab.localPath!.value = cwd;'));
    expect(localCwdUpdate, contains('tab.agentCwd = cwd;'));
    // The local cwd rides the native core's OSC 7 callback instead of a
    // second Dart-side scan of every output batch.
    expect(localCwdUpdate, contains(wiring));
  });

  test('README describes Agent context as scoped rather than complete', () {
    final readme = File('README.md').readAsStringSync();

    expect(readme, isNot(contains('all with full terminal context')));
    expect(readme, contains('tab-scoped session context'));
  });

  test('command message docs do not claim ANSI-clean output', () {
    final source = File(
      'lib/widgets/ai_assistant_panel_models.dart',
    ).readAsStringSync();

    expect(source, isNot(contains('already cleaned of ANSI')));
    expect(source, contains('may still contain ANSI escape sequences'));
  });

  test('panel runs every agent task under the standard execution budget', () {
    final source = File(
      'lib/widgets/ai_assistant_panel_loop.dart',
    ).readAsStringSync();
    expect(source, contains('budget: AgentExecutionBudget.standard()'));
  });

  test(
    'panel advertises update_plan stably from turn 1 when enabled (prompt-cache friendly)',
    () {
      final source = File(
        'lib/widgets/ai_assistant_panel_loop.dart',
      ).readAsStringSync();
      expect(source, contains('planEnabled: config.planToolEnabled'));
      expect(source, contains('planEnabled: () => config.planToolEnabled'));
      expect(source, contains('AgentPlanUpdated'));
    },
  );

  test('both write and edit apply paths back up before committing', () {
    final source = File(
      'lib/widgets/ai_assistant_panel_tooling.dart',
    ).readAsStringSync().replaceAll(RegExp(r'\s+'), ' ');
    const call = '(widget.fileBackupService ?? FileBackupService()) .backup(';
    final normalized = source.replaceAll(
      'FileBackupService()) .backup(',
      'FileBackupService()).backup(',
    );
    const needle = '(widget.fileBackupService ?? FileBackupService()).backup(';
    expect(needle.allMatches(normalized), hasLength(2), reason: call);
    for (final commit in ['proposal.content,', 'proposal.newContent,']) {
      final commitAt = normalized.indexOf(commit);
      final backupAt = normalized.lastIndexOf(needle, commitAt);
      expect(backupAt, isNonNegative, reason: commit);
      expect(
        normalized.substring(backupAt, commitAt).contains('adapter.commit('),
        isTrue,
        reason: 'backup must precede commit for $commit',
      );
    }
  });

  test('tab IndexedStack keys direct ExcludeFocus children by tab object', () {
    // Regression: placing ObjectKey(_tabs[i]) on an inner RepaintBoundary
    // instead of ExcludeFocus caused Flutter to reconcile IndexedStack
    // children by index when an earlier tab closed, unmounting surviving tabs
    // and wiping their AiAssistantOverlayState conversation history.
    final source = File('lib/app/main_views.dart').readAsStringSync();
    final bodyStart = source.indexOf('Widget _buildBody()');
    final bodyEnd = source.indexOf(
      'Widget _buildChromeBackgroundFill()',
      bodyStart,
    );
    expect(bodyStart, isNonNegative);
    expect(bodyEnd, greaterThan(bodyStart));
    final body = source.substring(bodyStart, bodyEnd);
    expect(
      body,
      matches(
        RegExp(
          r'ExcludeFocus\(\s*key:\s*ObjectKey\(_tabs\[i\]\),',
          multiLine: true,
        ),
      ),
    );
  });
}
