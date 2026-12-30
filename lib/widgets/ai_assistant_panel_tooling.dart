// ignore_for_file: invalid_use_of_protected_member

part of 'ai_assistant_panel.dart';

/// Host tool previews and approval UI. Model streaming belongs to AgentRunner.
extension _AiAgentToolingExt on _AiAssistantOverlayState {
  /// Makes an isolated, constrained decision while a command has produced no
  /// output. Sends only minimal context (goal summary, command, and output
  /// tail) instead of replaying the entire conversation history.
  Future<bool> _decideSilentCommand({
    required int gen,
    required AgentConfig config,
    AgentConfig? auxiliaryConfig,
    required String command,
    required List<String> lastThreeLines,
  }) async {
    if (!mounted || gen != _generation) return false;
    setState(() => _agentLoopStatus = 'Checking silent command…');
    final goalHint = _briefGoalHint();
    final messages = <AgentConversationItem>[
      AgentConversationItem.text(
        role: 'user',
        content:
            '${goalHint == null ? '' : 'Task context: $goalHint\n'}'
            'A command has produced no output for 60 seconds. '
            'Assess whether this is normal progress (e.g. build, download, test suite) '
            'or stuck/hung.\n'
            'Command: $command\n'
            'Last output (up to 3 lines):\n${lastThreeLines.isEmpty ? '(none)' : lastThreeLines.join('\n')}\n'
            'Reply with exactly CONTINUE to wait another 60 seconds, or STOP to terminate.',
      ),
    ];
    final session = AgentStreamClientSession();
    try {
      final result = LlmService.chatStream(
        config: auxiliaryConfig ?? config,
        messages: messages,
        session: session,
        profile: const AgentRequestProfile(
          systemPromptOverride:
              'You are a concise command watchdog. Reply with exactly CONTINUE or STOP.',
          allowedNativeToolNames: {},
          maxOutputTokens: 32,
          reasoningLevel: AgentReasoningLevel.disabled,
        ),
      );
      var text = '';
      await for (final event in result.stream) {
        if (event.kind == 'text') text += event.content;
      }
      return text.trim().toUpperCase().startsWith('CONTINUE');
    } catch (_) {
      return false;
    } finally {
      session.close(force: true);
      if (mounted && gen == _generation) {
        setState(() => _agentLoopStatus = 'Executing: $command');
      }
    }
  }

  String? _briefGoalHint() {
    final summary = _conversationHistory.summaryContent;
    if (summary != null && summary.isNotEmpty) {
      final clean = summary.replaceAll(RegExp(r'\s+'), ' ').trim();
      return clean.length <= 240 ? clean : '${clean.substring(0, 239)}…';
    }
    for (final item in _conversationHistory) {
      if (item.role == 'user' && item.content != null) {
        final clean = item.content!
            .replaceAll(RegExp(r'<session_context>[\s\S]*?</session_context>'), '')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        if (clean.isNotEmpty) {
          return clean.length <= 240 ? clean : '${clean.substring(0, 239)}…';
        }
      }
    }
    return null;
  }

  Future<String?> _runWebSearch({
    required int gen,
    required int iter,
    required String query,
    required bool enabled,
    int? turnId,
  }) async {
    // Optional `t=N ` prefix mirrors the per-turn tag the main loop adds
    // to its own log lines.  Without it the `web_search_ok` line would
    // be the only intra-turn record missing the prefix and would look
    // visually orphaned between two `t=N iter=N …` lines.
    final tp = turnId == null ? '' : 't=$turnId ';
    if (!enabled) {
      _logAgent(
        '${tp}iter=$iter web_search_skip reason=disabled query=${_logQuote(query)}',
      );
      // Mirror the "[Web search failed]" envelope shape so the model
      // applies the same recovery logic regardless of whether the
      // tool was off at config time vs failed at request time.
      return '[Web search failed]\n'
          'query: "${query.replaceAll('"', r'\"')}"\n'
          'reason: disabled\n'
          'message: Web search is disabled in Settings.\n\n'
          'Tell the user to open Settings → Agent → Web search to enable the tool and add a Brave Search API key. Proceed without web_search. Do NOT retry the same web_search tool call.';
    }

    setState(() => _agentLoopStatus = 'Searching the web: $query');
    _scrollToBottom();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    try {
      final results = await WebSearchService.search(query);
      if (!mounted || gen != _generation) return null;
      final elapsed = DateTime.now().millisecondsSinceEpoch - t0;
      _logAgent(
        '${tp}iter=$iter web_search_ok results=${results.length} '
        'elapsed_ms=$elapsed query=${_logQuote(query)}',
      );
      setState(() {
        _messages.add(
          _ChatMessage.notice(
            results.isEmpty
                ? '**Web search**: `$query` — no results'
                : '**Web search**: `$query` — ${results.length} result${results.length == 1 ? '' : 's'}',
          ),
        );
      });
      _scrollToBottom();
      return WebSearchService.formatForLlm(query, results);
    } on WebSearchException catch (e) {
      if (!mounted || gen != _generation) return null;
      _logAgent(
        '${tp}iter=$iter web_search_err kind=${e.kind.name} '
        'status=${e.statusCode ?? '-'} query=${_logQuote(query)}',
      );
      setState(() {
        _messages.add(
          _ChatMessage.notice(
            '**Web search failed**: `$query` — ${e.kind.name}',
          ),
        );
      });
      _scrollToBottom();
      return WebSearchService.formatErrorForLlm(query, e);
    } catch (e) {
      // Catch-all for non-WebSearchException failures (programmer
      // errors, dart:io quirks, etc.) — keep the agent loop alive.
      if (!mounted || gen != _generation) return null;
      _logAgent(
        '${tp}iter=$iter web_search_crash type=${e.runtimeType} '
        'msg=${_logQuote('$e')}',
      );
      return '[Web search failed]\n'
          'query: "${query.replaceAll('"', r'\"')}"\n'
          'reason: unknown\n'
          'message: ${e.toString().replaceAll('\n', ' ')}\n\n'
          'Proceed without web_search. Do NOT retry the same web_search tool call for the same query.';
    }
  }

  Future<AgentToolExecution> _proposeFileWrite({
    required ToolCall call,
    required int gen,
    required int iter,
    required String path,
    required String content,
    required bool enabled,
    int? turnId,
  }) async {
    // See `_runWebSearch` for the rationale behind the `tp` prefix —
    // every line emitted while we still consider ourselves "inside" a
    // turn carries the same `t=N ` tag.  Lines that fire AFTER the
    // proposal pauses the loop (the Apply/Reject UI handlers in
    // `_decideWriteProposal`) intentionally stay unprefixed because by
    // then we no longer know which turn they belong to — the user may
    // have started another conversation in the meantime.
    final tp = turnId == null ? '' : 't=$turnId ';
    if (!enabled) {
      _logAgent(
        '${tp}iter=$iter file_write_skip reason=disabled path=${_logQuote(path)}',
      );
      return _toolResult(
        call,
        '[File write failed]\n'
        'path: $path\n'
        'reason: disabled\n'
        'message: File write tool is disabled in Settings.\n\n'
        'Tell the user to open Settings → Agent → File write to enable the tool. Proceed without write_file. Do NOT retry the same write_file tool call.',
        isError: true,
      );
    }
    final adapter = widget.fileSystemAdapter;
    if (adapter == null || !adapter.isAvailable) {
      _logAgent(
        '${tp}iter=$iter file_write_skip reason=no_adapter path=${_logQuote(path)}',
      );
      return _toolResult(
        call,
        FileWriteService.formatErrorForLlm(
          path,
          const FileWriteException(
            FileWriteErrorKind.notSupported,
            'No filesystem adapter is available for this tab (likely a non-terminal tab or an SSH session that hasn\'t finished handshaking yet).',
          ),
        ),
        isError: true,
      );
    }

    setState(
      () => _agentLoopStatus = 'Previewing write: $path (${adapter.label})',
    );
    _scrollToBottom();

    FileWritePreview preview;
    try {
      preview = await adapter.preview(path);
    } on FileWriteException catch (e) {
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      _logAgent(
        '${tp}iter=$iter file_write_preview_err kind=${e.kind.name} '
        'path=${_logQuote(path)}',
      );
      return _toolResult(
        call,
        FileWriteService.formatErrorForLlm(path, e),
        isError: true,
      );
    } catch (e) {
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      _logAgent(
        '${tp}iter=$iter file_write_preview_crash type=${e.runtimeType} '
        'path=${_logQuote(path)} msg=${_logQuote('$e')}',
      );
      return _toolResult(
        call,
        FileWriteService.formatErrorForLlm(
          path,
          FileWriteException(FileWriteErrorKind.io, '$e'),
        ),
        isError: true,
      );
    }

    String? previousContent;
    if (preview.exists) {
      try {
        previousContent = await adapter.readContent(path);
      } catch (_) {
        previousContent = null; // too large / binary: fall back to no diff
      }
    }
    if (!mounted || gen != _generation) {
      return const AgentToolExecution.stopped();
    }
    String? homeDir;
    try {
      homeDir = await adapter.homeDirectory();
    } catch (_) {
      homeDir = null;
    }
    final writeBlocked = SensitivePathPolicy.writeBlockReason(
      preview.resolvedPath,
      homeDir: homeDir,
    );
    if (writeBlocked != null) {
      _logAgent(
        '${tp}iter=$iter file_write_blocked path=${_logQuote(preview.resolvedPath)}',
      );
      return _toolResult(
        call,
        '[File write blocked] $writeBlocked',
        isError: true,
      );
    }
    final highRiskWarning = SensitivePathPolicy.assessWritePath(
      preview.resolvedPath,
      workspaceRoot: adapter.currentDirectory,
      homeDir: homeDir,
    );
    final proposal = _WriteProposal(
      requestedPath: path,
      resolvedPath: preview.resolvedPath,
      content: content,
      preview: preview,
      agentGeneration: gen,
      previousContent: previousContent,
      highRiskWarning: highRiskWarning,
    );
    setState(() {
      _messages.add(_ChatMessage.writeProposal(proposal));
      // Pause signal for `_agentEngaged` — new input is queued (not sent
      // straight through) while this card awaits Apply/Reject.
      _pendingWriteProposal = proposal;
      // Status text reflects the wait — the chat card itself carries
      // the action buttons.
      _agentLoopStatus = 'Awaiting Apply for ${preview.resolvedPath}';
    });
    _scrollToBottom();
    _logAgent(
      '${tp}iter=$iter file_write_proposed exists=${preview.exists} '
      'bytes=${content.length} path=${_logQuote(preview.resolvedPath)}',
    );
    return const AgentToolExecution.paused();
  }

  Future<void> _decideWriteProposal(
    _WriteProposal proposal, {
    required bool apply,
    String? reason,
  }) async {
    // Idempotency: double-click on Apply during the in-flight commit
    // must be a no-op.  Same for clicking Reject after Apply has
    // already started.
    if (proposal.state != _WriteProposalState.pending) return;

    // Stale check: if the user fired off a new agent message between
    // proposal time and click time, [_generation] bumped and this
    // proposal is no longer part of an active conversation.  Mark
    // it visually rejected but do NOT touch the new conversation's
    // history (the new loop is busy and didn't ask for this).
    if (proposal.agentGeneration != _generation) {
      if (identical(_pendingWriteProposal, proposal)) {
        _pendingWriteProposal = null;
      }
      setState(() {
        proposal.state = _WriteProposalState.rejected;
        proposal.outcomeMessage =
            'Cancelled — newer conversation started before decision.';
      });
      return;
    }

    final config = widget.agentConfig;
    if (config == null) {
      if (identical(_pendingWriteProposal, proposal)) {
        _pendingWriteProposal = null;
      }
      setState(() {
        proposal.state = _WriteProposalState.failed;
        proposal.outcomeMessage = 'Agent is not configured.';
      });
      return;
    }

    String envelope;
    if (!apply) {
      setState(() {
        proposal.state = _WriteProposalState.rejected;
        proposal.outcomeMessage = reason;
      });
      envelope = FileWriteService.formatRejectionForLlm(
        proposal.requestedPath,
        reason: reason,
      );
      _logAgent('file_write_rejected path=${_logQuote(proposal.resolvedPath)}');
    } else {
      final adapter = widget.fileSystemAdapter;
      if (adapter == null || !adapter.isAvailable) {
        setState(() {
          proposal.state = _WriteProposalState.failed;
          proposal.outcomeMessage =
              'Filesystem adapter is no longer available (tab may have changed).';
        });
        envelope = FileWriteService.formatErrorForLlm(
          proposal.requestedPath,
          const FileWriteException(
            FileWriteErrorKind.notSupported,
            'Filesystem adapter became unavailable between preview and apply.',
          ),
        );
      } else {
        setState(() => proposal.state = _WriteProposalState.applying);
        try {
          final backup = await (widget.fileBackupService ?? FileBackupService())
              .backup(
                adapterLabel: adapter.label,
                path: proposal.resolvedPath,
                exists: proposal.preview.exists,
                readCurrent: () => adapter.readContent(proposal.requestedPath),
              );
          final result = await adapter.commit(
            proposal.requestedPath,
            proposal.content,
            expectedMtime: proposal.preview.mtime,
          );
          if (!mounted) return;
          setState(() {
            proposal.state = _WriteProposalState.applied;
            proposal.result = result;
            proposal.outcomeMessage = backup.cardNote;
          });
          envelope = FileWriteService.formatSuccessForLlm(
            result,
            backupLine: backup.envelopeLine,
          );
          _logAgent(
            'file_write_applied bytes=${result.bytesWritten} '
            'created=${result.created} path=${_logQuote(result.resolvedPath)}',
          );
        } on FileWriteException catch (e) {
          if (!mounted) return;
          setState(() {
            proposal.state = _WriteProposalState.failed;
            proposal.outcomeMessage = e.message;
          });
          envelope = FileWriteService.formatErrorForLlm(
            proposal.requestedPath,
            e,
          );
          _logAgent(
            'file_write_commit_err kind=${e.kind.name} '
            'path=${_logQuote(proposal.resolvedPath)}',
          );
        } catch (e) {
          if (!mounted) return;
          setState(() {
            proposal.state = _WriteProposalState.failed;
            proposal.outcomeMessage = '$e';
          });
          envelope = FileWriteService.formatErrorForLlm(
            proposal.requestedPath,
            FileWriteException(FileWriteErrorKind.io, '$e'),
          );
          _logAgent(
            'file_write_commit_crash type=${e.runtimeType} '
            'path=${_logQuote(proposal.resolvedPath)}',
          );
        }
      }
    }

    // If the chat was cleared while `adapter.commit` was in flight,
    // `_clearChat` already nulled the pause field — abort instead of
    // injecting a stale envelope into a freshly-cleared transcript.
    if (!mounted || !identical(_pendingWriteProposal, proposal)) return;
    // Clear the pause signal now that the decision has fully resolved and
    // the loop is about to resume.  Clearing here — rather than at the top —
    // keeps `_agentEngaged` true across the `adapter.commit` await above, so
    // input typed mid-commit is queued instead of flowing into a concurrent
    // `_agentRespond` that would bump `_generation` and collide with the
    // resume below.
    _pendingWriteProposal = null;
    // Return the decision to the same paused task and original tool call.
    // A plain reject stops the run; a reject with explicit guidance feeds the
    // note back so the model can revise its plan.
    final hasGuidance = reason != null && reason.trim().isNotEmpty;
    await _resumeAgentTool(
      envelope,
      isError: proposal.state != _WriteProposalState.applied,
      stop: !apply && !hasGuidance,
    );
  }

  Future<AgentToolExecution> _proposeFileEdit({
    required ToolCall call,
    required int gen,
    required int iter,
    required String path,
    required String oldString,
    required String newString,
    required bool replaceAll,
    required bool enabled,
    int? turnId,
  }) async {
    final tp = turnId == null ? '' : 't=$turnId ';
    if (!enabled) {
      _logAgent(
        '${tp}iter=$iter file_edit_skip reason=disabled path=${_logQuote(path)}',
      );
      return _toolResult(
        call,
        FileEditService.formatDisabledForLlm(path),
        isError: true,
      );
    }
    final adapter = widget.fileSystemAdapter;
    if (adapter == null || !adapter.isAvailable) {
      _logAgent(
        '${tp}iter=$iter file_edit_skip reason=no_adapter path=${_logQuote(path)}',
      );
      return _toolResult(
        call,
        FileEditService.formatAdapterErrorForLlm(
          path,
          const FileWriteException(
            FileWriteErrorKind.notSupported,
            'No filesystem adapter is available for this tab (likely a non-terminal tab or an SSH session that hasn\'t finished handshaking yet).',
          ),
        ),
        isError: true,
      );
    }

    setState(() => _agentLoopStatus = 'Reading: $path (${adapter.label})');
    _scrollToBottom();

    FileWritePreview preview;
    String current;
    try {
      preview = await adapter.preview(path);
      current = await adapter.readContent(path);
    } on FileWriteException catch (e) {
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      _logAgent(
        '${tp}iter=$iter file_edit_read_err kind=${e.kind.name} path=${_logQuote(path)}',
      );
      return _toolResult(
        call,
        FileEditService.formatAdapterErrorForLlm(path, e),
        isError: true,
      );
    } catch (e) {
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      _logAgent(
        '${tp}iter=$iter file_edit_read_crash type=${e.runtimeType} path=${_logQuote(path)} msg=${_logQuote('$e')}',
      );
      return _toolResult(
        call,
        FileEditService.formatAdapterErrorForLlm(
          path,
          FileWriteException(FileWriteErrorKind.io, '$e'),
        ),
        isError: true,
      );
    }

    final EditMatchResult matchResult;
    try {
      matchResult = FileEditService.applyEdit(
        current: current,
        oldString: oldString,
        newString: newString,
        replaceAll: replaceAll,
      );
    } on EditMatchException catch (e) {
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      final envelope = e.kind == EditMatchErrorKind.noMatch
          ? FileEditService.formatNoMatchForLlm(path, oldString)
          : FileEditService.formatAmbiguousForLlm(
              path,
              oldString,
              e.matchCount,
            );
      _logAgent(
        '${tp}iter=$iter file_edit_match_err kind=${e.kind.name} '
        'count=${e.matchCount} path=${_logQuote(path)}',
      );
      return _toolResult(call, envelope, isError: true);
    }

    if (!mounted || gen != _generation) {
      return const AgentToolExecution.stopped();
    }
    String? homeDir;
    try {
      homeDir = await adapter.homeDirectory();
    } catch (_) {
      homeDir = null;
    }
    final editBlocked = SensitivePathPolicy.writeBlockReason(
      preview.resolvedPath,
      homeDir: homeDir,
    );
    if (editBlocked != null) {
      _logAgent(
        '${tp}iter=$iter file_edit_blocked path=${_logQuote(preview.resolvedPath)}',
      );
      return _toolResult(
        call,
        '[File edit blocked] $editBlocked',
        isError: true,
      );
    }
    final highRiskWarning = SensitivePathPolicy.assessWritePath(
      preview.resolvedPath,
      workspaceRoot: adapter.currentDirectory,
      homeDir: homeDir,
    );
    final proposal = _EditProposal(
      requestedPath: path,
      resolvedPath: preview.resolvedPath,
      oldString: oldString,
      newString: newString,
      currentContent: current,
      newContent: matchResult.newContent,
      matchCount: matchResult.matchCount,
      mtime: preview.mtime,
      agentGeneration: gen,
      highRiskWarning: highRiskWarning,
    );
    setState(() {
      _messages.add(_ChatMessage.editProposal(proposal));
      // Pause signal for `_agentEngaged` — new input is queued while this
      // diff card awaits Apply/Reject.
      _pendingEditProposal = proposal;
      _agentLoopStatus = 'Awaiting Apply for edit to ${preview.resolvedPath}';
    });
    _scrollToBottom();
    _logAgent(
      '${tp}iter=$iter file_edit_proposed matches=${matchResult.matchCount} '
      'path=${_logQuote(preview.resolvedPath)}',
    );
    return const AgentToolExecution.paused();
  }

  Future<void> _decideEditProposal(
    _EditProposal proposal, {
    required bool apply,
    String? reason,
  }) async {
    if (proposal.state != _EditProposalState.pending) return;

    if (proposal.agentGeneration != _generation) {
      if (identical(_pendingEditProposal, proposal)) {
        _pendingEditProposal = null;
      }
      setState(() {
        proposal.state = _EditProposalState.rejected;
        proposal.outcomeMessage =
            'Cancelled — newer conversation started before decision.';
      });
      return;
    }

    final config = widget.agentConfig;
    if (config == null) {
      if (identical(_pendingEditProposal, proposal)) {
        _pendingEditProposal = null;
      }
      setState(() {
        proposal.state = _EditProposalState.failed;
        proposal.outcomeMessage = 'Agent is not configured.';
      });
      return;
    }

    String envelope;
    if (!apply) {
      setState(() {
        proposal.state = _EditProposalState.rejected;
        proposal.outcomeMessage = reason;
      });
      envelope = FileEditService.formatRejectionForLlm(
        proposal.requestedPath,
        reason: reason,
      );
      _logAgent('file_edit_rejected path=${_logQuote(proposal.resolvedPath)}');
    } else {
      final adapter = widget.fileSystemAdapter;
      if (adapter == null || !adapter.isAvailable) {
        setState(() {
          proposal.state = _EditProposalState.failed;
          proposal.outcomeMessage =
              'Filesystem adapter is no longer available (tab may have changed).';
        });
        envelope = FileEditService.formatAdapterErrorForLlm(
          proposal.requestedPath,
          const FileWriteException(
            FileWriteErrorKind.notSupported,
            'Filesystem adapter became unavailable between proposal and apply.',
          ),
        );
      } else {
        setState(() => proposal.state = _EditProposalState.applying);
        try {
          final backup = await (widget.fileBackupService ?? FileBackupService())
              .backup(
                adapterLabel: adapter.label,
                path: proposal.resolvedPath,
                exists: true,
                readCurrent: () async => proposal.currentContent,
              );
          final result = await adapter.commit(
            proposal.requestedPath,
            proposal.newContent,
            expectedMtime: proposal.mtime,
          );
          if (!mounted) return;
          setState(() {
            proposal.state = _EditProposalState.applied;
            proposal.result = result;
            proposal.outcomeMessage = backup.cardNote;
          });
          envelope = FileEditService.formatSuccessForLlm(
            proposal.matchCount,
            result,
            backupLine: backup.envelopeLine,
          );
          _logAgent(
            'file_edit_applied matches=${proposal.matchCount} '
            'path=${_logQuote(result.resolvedPath)}',
          );
        } on FileWriteException catch (e) {
          if (!mounted) return;
          setState(() {
            proposal.state = _EditProposalState.failed;
            proposal.outcomeMessage = e.message;
          });
          envelope = FileEditService.formatAdapterErrorForLlm(
            proposal.requestedPath,
            e,
          );
          _logAgent(
            'file_edit_commit_err kind=${e.kind.name} '
            'path=${_logQuote(proposal.resolvedPath)}',
          );
        } catch (e) {
          if (!mounted) return;
          setState(() {
            proposal.state = _EditProposalState.failed;
            proposal.outcomeMessage = '$e';
          });
          envelope = FileEditService.formatAdapterErrorForLlm(
            proposal.requestedPath,
            FileWriteException(FileWriteErrorKind.io, '$e'),
          );
          _logAgent(
            'file_edit_commit_crash type=${e.runtimeType} '
            'path=${_logQuote(proposal.resolvedPath)}',
          );
        }
      }
    }

    // Mirror `_decideWriteProposal`: if the chat was cleared while the commit
    // was in flight, `_clearChat` already nulled the pause field — abort
    // instead of injecting a stale envelope into the cleared transcript.
    if (!mounted || !identical(_pendingEditProposal, proposal)) return;
    // Clear the pause signal once the decision is fully resolved (mirrors
    // `_decideWriteProposal`): keep `_agentEngaged` true across the commit
    // await so mid-commit input queues rather than racing the resume.
    _pendingEditProposal = null;
    final hasGuidance = reason != null && reason.trim().isNotEmpty;
    await _resumeAgentTool(
      envelope,
      isError: proposal.state != _EditProposalState.applied,
      stop: !apply && !hasGuidance,
    );
  }

  /// Resolve a dangerous-command [_DangerProposal] when the user
  /// clicks Approve / Reject.  Unlike [_decideWriteProposal] this is
  /// fire-and-forget from the UI's perspective: the agent loop is
  /// already awaiting [_DangerProposal.decision] inside the for-loop
  /// over commands, so we just complete that Future and the loop
  /// resumes in place.
  ///
  /// Idempotent (double-click on Approve is a no-op) and
  /// stale-conversation-safe (if the user fired a new agent turn
  /// between proposal time and click time, the older proposal
  /// silently resolves as rejected without starting the command).
  void _decideDangerProposal(
    _DangerProposal proposal, {
    required bool approve,
    String? reason,
  }) {
    if (proposal.decision.isCompleted) return;

    if (proposal.agentGeneration != _generation) {
      // Same staleness handling as [_decideWriteProposal]: visibly
      // reject, complete the future as false so the original loop's
      // staleness check fires and bails out cleanly.
      setState(() => proposal.state = _DangerProposalState.rejected);
      _logAgent('risk_stale level=${proposal.assessment.level.name}');
      proposal.decision.complete((approved: false, reason: null));
      return;
    }

    final cleanReason = reason?.trim();
    setState(() {
      proposal.state = approve
          ? _DangerProposalState.running
          : _DangerProposalState.rejected;
      if (!approve && cleanReason != null && cleanReason.isNotEmpty) {
        proposal.rejectReason = cleanReason;
      }
    });
    final ruleTag =
        'level=${proposal.assessment.level.name} '
        'source=${proposal.assessment.source.name}';
    _logAgent(
      approve ? 'danger_approved $ruleTag' : 'danger_rejected $ruleTag',
    );
    proposal.decision.complete((
      approved: approve,
      reason: cleanReason == null || cleanReason.isEmpty ? null : cleanReason,
    ));
  }

  /// Resolve a [_QuestionProposal] when the user taps an option button
  /// OR (for "Other") submits free text via the main chat input — see
  /// `_send()`'s pending-question short-circuit in
  /// `ai_assistant_panel.dart`.  Idempotent (a second call after the
  /// first is a no-op) and stale-conversation-safe: answering a
  /// proposal from an abandoned generation resolves it as [stale]
  /// without touching the new conversation's history — same shape as
  /// [_decideDangerProposal].
  void _decideQuestionProposal(
    _QuestionProposal proposal, {
    required String answer,
  }) {
    if (proposal.decision.isCompleted) return;

    if (proposal.agentGeneration != _generation) {
      setState(() => proposal.state = _QuestionProposalState.stale);
      _logAgent('ask_user_question_stale header=${_logQuote(proposal.header)}');
      proposal.decision.complete(null);
      return;
    }

    setState(() {
      proposal.state = _QuestionProposalState.answered;
      proposal.answerText = answer;
      if (identical(_pendingQuestionProposal, proposal)) {
        _pendingQuestionProposal = null;
      }
    });
    proposal.decision.complete(answer);
  }

  /// User tapped "Other" on a pending [_QuestionProposal].  Does NOT
  /// complete `proposal.decision` — just flips the card to its
  /// "answering below" hint state and hands focus to the main chat
  /// input.  The actual completion happens when `_send()` sees
  /// `_pendingQuestionProposal` still set and calls
  /// [_decideQuestionProposal] with whatever the user typed.
  void _beginCustomQuestionAnswer(_QuestionProposal proposal) {
    if (proposal.decision.isCompleted) return;
    setState(() => proposal.state = _QuestionProposalState.awaitingCustom);
    if (mounted) {
      FocusScope.of(context).requestFocus(_agentInputFocusNode);
    }
  }

  // ── MCP tool call helpers ──────────────────────────────────────────

  /// Execute an MCP tool call via [McpService].  Returns the result
  /// directly — all errors (connection lost, timeout, protocol error)
  /// are captured as [McpToolResult.isError] so the agent loop never
  /// has to catch exceptions from the MCP layer.
  Future<McpToolResult> _executeMcpCall(int gen, ToolCall call) async {
    final serverId = call.mcpServerId!;
    final toolName = call.mcpToolName!;
    return await McpService.callTool(
      serverId: serverId,
      toolName: toolName,
      arguments: call.mcpParams,
    );
  }
}
