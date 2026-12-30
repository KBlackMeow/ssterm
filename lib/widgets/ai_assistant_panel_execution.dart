// ignore_for_file: invalid_use_of_protected_member

part of 'ai_assistant_panel.dart';

/// Host adapter: filesystem, MCP and command execution plus their approval UI.
/// It returns outcomes; model scheduling and transcript pairing belong to Runner.
extension _AiAgentExecutionExt on _AiAssistantOverlayState {
  AgentToolExecution _toolResult(
    ToolCall call,
    String content, {
    bool isError = false,
    List<AgentImageAttachment> images = const [],
  }) => AgentToolExecution.completed(
    AgentToolResult(
      toolCallId: call.id,
      content: content,
      isError: isError,
      images: images,
    ),
  );

  Future<AgentToolExecution> _executeAgentTool(
    AgentToolCall nativeCall,
    AgentRunner runner, {
    required int gen,
    required AgentConfig config,
    required int turnId,
  }) async {
    if (!mounted || gen != _generation || runner.isCancelled) {
      return const AgentToolExecution.stopped();
    }
    final call = ToolCall(
      id: nativeCall.id,
      name: nativeCall.name,
      arguments: nativeCall.arguments,
    );
    final iter = runner.iteration;
    if (call.isWebSearch && call.query != null) {
      final content = await _runWebSearch(
        gen: gen,
        iter: iter,
        turnId: turnId,
        query: call.query!,
        enabled: config.webSearchEnabled,
      );
      return content == null
          ? const AgentToolExecution.stopped()
          : _toolResult(call, content);
    }
    if (call.isReadImage && call.path != null) {
      try {
        final image = await AgentImageAttachmentReader.read(
          path: call.path!,
          workspaceRoot:
              widget.fileSystemAdapter?.currentDirectory ??
              Directory.current.path,
        );
        if (!mounted || gen != _generation) {
          return const AgentToolExecution.stopped();
        }
        setState(() => _agentLoopStatus = 'Image loaded: ${image.displayName}');
        return _toolResult(
          call,
          'Loaded image: ${image.displayName}',
          images: [image],
        );
      } on AgentImageAttachmentException catch (error) {
        return _toolResult(
          call,
          '[Image read failed] ${error.message}',
          isError: true,
        );
      }
    }
    if (call.name == 'explore') {
      final task = (call.arguments['task'] as String? ?? '').trim();
      final scope = call.arguments['scope'] as String?;
      if (task.isEmpty) {
        return _toolResult(
          call,
          '[explore failed] task is required.',
          isError: true,
        );
      }
      setState(() => _agentLoopStatus = 'Exploring: $task');
      final contextWindow = config.resolvedModel == null
          ? null
          : config.current?.modelContextWindows[config.resolvedModel];
      final allowBash = widget.onExecuteAsync != null;
      final subagent = AgentExploreSubagent(
        modelFactory: (subPrompt) => ExploreLlmAgentModel(
          config: config,
          systemPrompt: subPrompt,
          allowedToolNames: allowBash
              ? AgentExploreSubagent.allowedToolNames
              : AgentExploreSubagent.allowedToolNames
                    .where((n) => n != 'bash')
                    .toSet(),
          conversationId: '${_sessionStore.sessionId}-explore-${call.id}',
        ),
        outputStore: _outputStore,
        fileSystem: widget.fileSystemAdapter,
        sessionRegistry: _sessionRegistry,
        currentSessionId: _sessionStore.sessionId,
        dangerousPolicy: config.dangerousPolicy,
        dlpRedactionEnabled: config.dlpRedactionEnabled,
        contextWindowTokens: contextWindow,
        ioLimiter: _exploreIoLimiter,
        runReadOnlyShell: widget.onExecuteAsync == null
            ? null
            : (cmd, {required isCancelled}) async {
                final exec = await widget.onExecuteAsync!(
                  cmd,
                  isCancelled: isCancelled,
                );
                if (exec == null) return null;
                return (output: exec.output, exitCode: exec.exitCode);
              },
      );
      final report = await subagent.run(
        task: task,
        scope: scope,
        isParentCancelled: () => !mounted || gen != _generation || runner.isCancelled,
      );
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      setState(
        () => _messages.add(
          _ChatMessage.toolOutput(
            toolName: 'explore',
            content: report.content,
            isError: report.isError,
          ),
        ),
      );
      return _toolResult(call, report.content, isError: report.isError);
    }
    if (AgentSessionReadTools.toolNames.contains(call.name)) {
      final result = await AgentSessionReadTools(
        registry: _sessionRegistry,
        currentSessionId: _sessionStore.sessionId,
      ).execute(call.name, call.arguments);
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      return _toolResult(call, result.content, isError: result.isError);
    }
    if (call.isReadOutput ||
        call.isGrepOutput ||
        call.isReadFile ||
        call.isGrepFile ||
        call.isListDir ||
        call.isGlobFiles ||
        call.isGrepDir) {
      final contextWindow = config.resolvedModel == null
          ? null
          : config.current?.modelContextWindows[config.resolvedModel];
      final maxReadBytes = AgentReadTools.maxReadBytesForContextWindow(
        contextWindow,
      );
      final result = await AgentReadTools(
        outputStore: _outputStore,
        fileSystem: widget.fileSystemAdapter,
        maxReadBytes: maxReadBytes,
        confirmSensitiveRead: (path, reason) => _confirmSensitiveToolAction(
          gen: gen,
          commandDisplay: '${call.name} $path',
          reason: reason,
        ),
        remoteExec: widget.onExecuteAsync == null
            ? null
            : (cmd) async {
                final exec = await widget.onExecuteAsync!(
                  cmd,
                  isCancelled: () => gen != _generation,
                );
                return exec?.output;
              },
      ).execute(call.name, call.arguments);
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      setState(
        () => _messages.add(
          _ChatMessage.toolOutput(
            toolName: call.name,
            content: result.content,
            isError: result.isError,
          ),
        ),
      );
      final llmContent = config.dlpRedactionEnabled
          ? SecretRedactor.redact(result.content)
          : result.content;
      return _toolResult(call, llmContent, isError: result.isError);
    }
    if (call.isMcp && call.mcpServerId != null && call.mcpToolName != null) {
      final serverId = call.mcpServerId!;
      final toolName = call.mcpToolName!;
      final meta = McpService.findTool(serverId, toolName);
      final mcpRiskLevel = meta?.destructiveHint == true
          ? CommandRiskLevel.dangerous
          : meta?.readOnlyHint == true
          ? CommandRiskLevel.normal
          : CommandRiskLevel.warning;
      if (CommandRisk.needsConfirmation(
        mcpRiskLevel,
        autoExecute: _autoExecute,
      )) {
        final mcpReason = meta?.destructiveHint == true
            ? 'MCP tool "$toolName" ($serverId) is marked destructive'
            : 'MCP tool "$toolName" ($serverId) may modify external state';
        final decision = await _confirmSensitiveToolDecision(
          gen: gen,
          commandDisplay:
              'mcp:$serverId/$toolName ${ToolCallDisplayFormatter.formatArguments(call.mcpParams)}',
          reason: mcpReason,
          level: mcpRiskLevel,
        );
        if (!mounted || gen != _generation) {
          return const AgentToolExecution.stopped();
        }
        if (!decision.approved) {
          if (decision.reason != null && decision.reason!.trim().isNotEmpty) {
            return _toolResult(
              call,
              '[MCP tool rejected by user]\n'
              'server: $serverId\n'
              'tool: $toolName\n'
              'reason: ${decision.reason!.trim()}\n\n'
              'Adjust your plan based on the user\'s guidance.',
              isError: true,
            );
          }
          return const AgentToolExecution.stopped();
        }
      }
      setState(() => _agentLoopStatus = 'Calling MCP: $toolName');
      final result = await _executeMcpCall(gen, call);
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      setState(
        () => _messages.add(
          _ChatMessage.mcpResult(
            serverId: serverId,
            toolName: toolName,
            result: result,
          ),
        ),
      );
      final rawText = result.textContent.isEmpty
          ? 'MCP tool returned ${result.content.length} content block(s).'
          : result.textContent;
      final formatted = await _formatBoundedMcpOutput(
        serverId: serverId,
        toolName: toolName,
        rawText: rawText,
      );
      final llmMcpContent = config.dlpRedactionEnabled
          ? SecretRedactor.redact(formatted)
          : formatted;
      return _toolResult(
        call,
        llmMcpContent,
        isError: result.isError,
      );
    }
    if (call.isWriteFile && call.path != null && call.content != null) {
      return _proposeFileWrite(
        call: call,
        gen: gen,
        iter: iter,
        turnId: turnId,
        path: call.path!,
        content: call.content!,
        enabled: config.fileWriteEnabled,
      );
    }
    if (call.isEditFile &&
        call.path != null &&
        call.oldString != null &&
        call.newString != null) {
      return _proposeFileEdit(
        call: call,
        gen: gen,
        iter: iter,
        turnId: turnId,
        path: call.path!,
        oldString: call.oldString!,
        newString: call.newString!,
        replaceAll: call.replaceAll,
        enabled: config.fileWriteEnabled,
      );
    }
    if (call.isAskUserQuestion &&
        call.question != null &&
        call.header != null &&
        call.options.length >= 2) {
      final proposal = _QuestionProposal(
        question: call.question!,
        header: call.header!,
        options: [
          for (final option in call.options)
            _QuestionOption(
              label: option.label,
              description: option.description,
            ),
        ],
        agentGeneration: gen,
      );
      setState(() {
        _messages.add(_ChatMessage.questionProposal(proposal));
        _pendingQuestionProposal = proposal;
        _agentLoopStatus = 'Awaiting answer: ${proposal.header}';
      });
      _scrollToBottom();
      final answer =
          await (_agentRunner?.waitForUser(proposal.decision.future) ??
              proposal.decision.future);
      if (!mounted || gen != _generation || answer == null) {
        return const AgentToolExecution.stopped();
      }
      setState(() {
        _messages.add(_ChatMessage.user(answer));
        _agentLoopStatus = null;
      });
      return _toolResult(call, answer);
    }
    if (call.isShell &&
        call.command != null &&
        call.command!.trim().isNotEmpty) {
      return _executeAgentCommand(
        call,
        gen: gen,
        config: config,
        turnId: turnId,
        iter: iter,
      );
    }
    return _toolResult(
      call,
      '[Tool failed] Invalid tool arguments.',
      isError: true,
    );
  }

  Future<AgentToolExecution> _executeAgentCommand(
    ToolCall toolCall, {
    required int gen,
    required AgentConfig config,
    required int turnId,
    required int iter,
  }) async {
    if (widget.onExecuteAsync == null) {
      return AgentToolExecution.stopped(
        AgentToolResult(
          toolCallId: toolCall.id,
          content:
              '[Tool call was not executed: the active tab has no command executor.]',
          isError: true,
        ),
      );
    }
    final command = toolCall.command!.trim();
    final operationalRejection = CommandSafety.reason(command);
    final assessment = CommandRisk.assess(
      command: command,
      aiLevel: toolCall.riskLevel,
      aiReason: toolCall.riskReason,
      policy: config.dangerousPolicy,
    );
    final needsConfirm =
        operationalRejection == null &&
        CommandRisk.needsConfirmation(
          assessment.level,
          autoExecute: _autoExecute,
        );
    _DangerProposal? proposal;
    if (needsConfirm) {
      proposal = _DangerProposal(
        command: command,
        reason: toolCall.reason,
        assessment: assessment,
        agentGeneration: gen,
      );
      _pendingDangerProposal = proposal;
      setState(() {
        _messages.add(_ChatMessage.dangerProposal(proposal!));
        _agentLoopStatus = assessment.level != CommandRiskLevel.normal
            ? 'Awaiting approval: ${assessment.reason}'
            : 'Awaiting confirmation to run command';
      });
      _scrollToBottom();
      if (assessment.level == CommandRiskLevel.dangerous) {
        _logSafety(
          't=$turnId danger_detected side=agent iter=$iter '
          'rule=${assessment.hostPatternId ?? 'ai'} '
          'source=${assessment.hostRuleSource?.name ?? assessment.source.name}',
        );
      }
      final decision =
          await (_agentRunner?.waitForUser(proposal.decision.future) ??
              proposal.decision.future);
      if (identical(_pendingDangerProposal, proposal)) {
        _pendingDangerProposal = null;
      }
      if (!mounted || gen != _generation) {
        return const AgentToolExecution.stopped();
      }
      if (!decision.approved) {
        if (assessment.level == CommandRiskLevel.dangerous) {
          _logSafety(
            't=$turnId danger_rejected side=agent iter=$iter '
            'rule=${assessment.hostPatternId ?? 'ai'} '
            'source=${assessment.hostRuleSource?.name ?? assessment.source.name}',
          );
        }
        final note = decision.reason?.trim();
        if (note != null && note.isNotEmpty) {
          return _toolResult(
            toolCall,
            '[Command rejected by user]\n'
            'command: $command\n'
            'reason: $note\n\n'
            'The user rejected this command with guidance. Do NOT re-run the same command; adjust your approach based on their note.',
            isError: true,
          );
        }
        return const AgentToolExecution.stopped();
      }
      if (proposal.command != command ||
          proposal.agentGeneration != _generation) {
        return const AgentToolExecution.stopped();
      }
    }
    if (!mounted || gen != _generation) {
      return const AgentToolExecution.stopped();
    }
    if (assessment.level == CommandRiskLevel.dangerous) {
      _logSafety(
        't=$turnId danger_approved side=agent iter=$iter '
        'rule=${assessment.hostPatternId ?? 'ai'} '
        'source=${assessment.hostRuleSource?.name ?? assessment.source.name}',
      );
    }
    setState(() => _agentLoopStatus = 'Executing: $command');
    final commandMessage = _ChatMessage.system(
      text: '',
      commandRun: command,
      commandPurpose: toolCall.reason,
      commandExitCode: null,
      commandRisk: assessment,
      commandLastThreeLines: const [],
      commandRunning: true,
    );
    setState(() => _messages.add(commandMessage));
    _scrollToBottom();
    final result = await widget.onExecuteAsync!(
      command,
      isCancelled: () => gen != _generation,
      onUpdate: (update) {
        if (!mounted || gen != _generation) return;
        setState(
          () => commandMessage.commandLastThreeLines = update.lastThreeLines,
        );
        _scrollToBottom();
      },
      onSilence: (lastThreeLines) => _decideSilentCommand(
        gen: gen,
        config: config,
        command: command,
        lastThreeLines: lastThreeLines,
      ),
    );
    if (!mounted || gen != _generation) {
      return const AgentToolExecution.stopped();
    }
    setState(() {
      if (proposal != null) proposal.state = _DangerProposalState.ran;
      commandMessage.text = result?.output ?? '';
      commandMessage.commandExitCode = result?.exitCode;
      commandMessage.commandRunning = false;
    });
    _scrollToBottom();
    AgentOutputReference? artifact;
    if (result != null && result.output.isNotEmpty) {
      try {
        artifact = await _outputStore.save(result.output);
      } catch (error) {
        _logAgent('output_artifact_save_failed type=${error.runtimeType}');
      }
    }
    final formattedFeedback = _commandFeedbackFormatter.format(
      command,
      result,
      toolCallId: toolCall.id,
      toolName: toolCall.name,
      risk: assessment,
      artifact: artifact,
    );
    final llmFeedback = config.dlpRedactionEnabled
        ? SecretRedactor.redact(formattedFeedback)
        : formattedFeedback;
    return _toolResult(
      toolCall,
      llmFeedback,
      isError: result?.exitCode != null && result!.exitCode != 0,
    );
  }

  /// Prompts the user via the existing approval card for a non-shell sensitive
  /// tool action (such as reading a sensitive path or calling a mutating MCP
  /// tool). Returns true only when explicitly approved in the current run.
  Future<bool> _confirmSensitiveToolAction({
    required int gen,
    required String commandDisplay,
    required String reason,
    CommandRiskLevel level = CommandRiskLevel.dangerous,
  }) async => (await _confirmSensitiveToolDecision(
    gen: gen,
    commandDisplay: commandDisplay,
    reason: reason,
    level: level,
  )).approved;

  Future<({bool approved, String? reason})> _confirmSensitiveToolDecision({
    required int gen,
    required String commandDisplay,
    required String reason,
    CommandRiskLevel level = CommandRiskLevel.dangerous,
  }) async {
    if (!mounted || gen != _generation) return (approved: false, reason: null);
    final proposal = _DangerProposal(
      command: commandDisplay,
      reason: reason,
      assessment: CommandRiskAssessment(
        level: level,
        reason: reason,
        aiLevel: null,
        hostLevel: level,
        source: CommandRiskSource.hostOverride,
      ),
      agentGeneration: gen,
    );
    _pendingDangerProposal = proposal;
    setState(() {
      _messages.add(_ChatMessage.dangerProposal(proposal));
      _agentLoopStatus = 'Awaiting approval: $reason';
    });
    _scrollToBottom();
    final decision =
        await (_agentRunner?.waitForUser(proposal.decision.future) ??
            proposal.decision.future);
    if (identical(_pendingDangerProposal, proposal)) {
      _pendingDangerProposal = null;
    }
    if (!mounted || gen != _generation) return (approved: false, reason: null);
    if (decision.approved) {
      setState(() => proposal.state = _DangerProposalState.ran);
    }
    return decision;
  }

  /// Bounds large MCP text payloads to 4 KB inline while saving the full output
  /// in [_outputStore] so the model can page through it via `read_output`.
  Future<String> _formatBoundedMcpOutput({
    required String serverId,
    required String toolName,
    required String rawText,
  }) async {
    const maxInlineBytes = 4 * 1024;
    final bytes = utf8.encode(rawText);
    if (bytes.length <= maxInlineBytes) return rawText;
    AgentOutputReference? artifact;
    try {
      artifact = await _outputStore.save(rawText);
    } catch (error) {
      _logAgent('mcp_output_artifact_save_failed type=${error.runtimeType}');
    }
    final head = utf8.decode(bytes.sublist(0, 2048), allowMalformed: true);
    final tail = utf8.decode(
      bytes.sublist(bytes.length - 2048),
      allowMalformed: true,
    );
    final elided = bytes.length - 4096;
    final header = StringBuffer()
      ..writeln('[MCP output truncated: $serverId/$toolName]')
      ..writeln(
        '[feedback_truncated=true reason="${bytes.length} bytes returned, ~4 KB sent; use read_output for stored ranges"]',
      );
    if (artifact != null) {
      header.writeln(
        '[output_artifact id=${artifact.id} stored_bytes=${artifact.storedBytes} '
        'original_bytes=${artifact.originalBytes} truncated=${artifact.truncated}]',
      );
    }
    header
      ..writeln(head)
      ..writeln('... [$elided bytes elided] ...')
      ..write(tail);
    return header.toString();
  }
}
