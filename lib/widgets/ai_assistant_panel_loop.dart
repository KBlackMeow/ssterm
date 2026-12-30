// ignore_for_file: invalid_use_of_protected_member

part of 'ai_assistant_panel.dart';

/// Flutter adapter for the headless runner. Rendering never schedules a model
/// turn; user decisions are returned to the runner that requested them.
extension _AiAgentLoopExt on _AiAssistantOverlayState {
  Future<void> _agentRespond(
    String userText, {
    List<AgentImageAttachment> images = const [],
    DateTime? timestamp,
  }) async {
    final gen = ++_generation;
    _continuableNotice = null;
    final config = widget.agentConfig;
    if (config == null) {
      setState(
        () => _messages.add(
          _ChatMessage.ai(
            text: '',
            error:
                'Agent is not configured. Go to Settings → Agent to set it up.',
          ),
        ),
      );
      return;
    }
    _markAgentBusy();
    final String body;
    if (_conversationHistory.isEmpty) {
      final ctx = await _buildSessionContext();
      if (!mounted || gen != _generation) return;
      body = ctx == null ? userText : '$ctx\n\n$userText';
    } else {
      final environment = widget.executionEnvironment;
      body = environment == null || environment.isEmpty
          ? userText
          : '<command_environment>$environment</command_environment>\n\n$userText';
    }
    _conversationHistory.add(
      AgentConversationItem.text(
        role: 'user',
        content: body,
        images: images,
        timestamp: timestamp ?? DateTime.now(),
      ),
    );
    await SkillService.startupReady;
    if (!mounted || gen != _generation) return;
    final turnId = ++_agentTurnSeq;
    _planMessage = null;
    var activeReasoningLevel = AgentReasoningLevel.high;
    final taskNotesStore = config.taskNotesEnabled
        ? AgentTaskNotesStore(
            sessionId: _sessionStore.sessionId,
            taskId: 'turn-$turnId',
          )
        : null;
    late final AgentRunner runner;
    runner = AgentRunner(
      history: _conversationHistory,
      model: LlmAgentModel(
        config,
        conversationId: _sessionStore.sessionId,
        planEnabled: () => config.planToolEnabled,
        notesEnabled: () => config.taskNotesEnabled,
        exploreEnabled: () => true,
        reasoningLevel: () => activeReasoningLevel,
      ),
      contextBudget: AgentContextBudget.forContextWindow(
        config.resolvedModel == null
            ? null
            : config.current?.modelContextWindows[config.resolvedModel],
      ),
      budget: AgentExecutionBudget.standard(),
      lastPromptTokenCount: _lastAgentPromptTokenCount,
      isConcurrentReadOnly: (call) => _isConcurrentReadOnlyCall(call, config),
      maxReadOnlyConcurrency: 4,
      saveOutput: (output) async {
        try {
          return await _outputStore.save(output);
        } catch (_) {
          return null;
        }
      },
      taskNotes: taskNotesStore,
      hookRunner: _hookRunner,
      sessionId: _sessionStore.sessionId,
      workingDirectory: widget.fileSystemAdapter?.currentDirectory,
      onEscalateReasoning: (level) => activeReasoningLevel = level,
      registry: () => AgentToolRegistry.build(
        webSearchEnabled: config.webSearchEnabled,
        fileWriteEnabled: config.fileWriteEnabled,
        skillsEnabled: SkillService.filterEnabled(
          config.enabledSkills,
        ).isNotEmpty,
        planEnabled: config.planToolEnabled,
        notesEnabled: config.taskNotesEnabled,
        exploreEnabled: true,
        mcpTools: config.mcpEnabled ? McpService.allTools : const [],
        imageInputEnabled:
            config.current == null ||
            config.resolvedModel == null ||
            LlmService.supportsImageInput(
              config.current!,
              config.resolvedModel!,
            ),
      ),
      skills: {
        for (final skill in SkillService.filterEnabled(config.enabledSkills))
          skill.id: skill.description,
      },
      loadSkill: SkillService.loadBody,
      executeTool: (call, runner) => _executeAgentTool(
        call,
        runner,
        gen: gen,
        config: config,
        turnId: turnId,
      ),
      log: (message) => _logAgent('t=$turnId $message'),
    );
    _agentRunner = runner;
    _subscribeToRunner(runner, gen);
    await _driveAgentRunner(runner, gen);
  }

  Future<String?> _buildSessionContext() async {
    final adapter = widget.fileSystemAdapter;
    String? home;
    if (adapter != null) {
      try {
        home = await adapter.homeDirectory();
      } catch (_) {
        home = null;
      }
    }
    return SessionContext.build(
      activeTab: adapter?.label,
      cwd: adapter?.currentDirectory,
      home: home,
      executionEnvironment: widget.executionEnvironment,
      now: DateTime.now(),
    );
  }

  static String _planMarkdown(List<AgentPlanStep> steps) {
    final lines = [
      for (final s in steps)
        switch (s.status) {
          'completed' => '- [x] ${s.step}',
          'in_progress' => '- [ ] **${s.step}** (in progress)',
          _ => '- [ ] ${s.step}',
        },
    ];
    return '**Plan**\n\n${lines.join('\n')}';
  }

  /// Picks a stopped task back up in a new run, which has a fresh budget.
  void _continueAgent() {
    if (_agentEngaged || _continuableNotice == null) return;
    const text = 'continue';
    setState(() {
      _continuableNotice = null;
      _messages.add(_ChatMessage.user(text));
    });
    _agentRespond(text);
    _scrollToBottom();
  }

  void _markAgentBusy() => setState(() => _agentBusy = true);

  Future<void> _driveAgentRunner(
    AgentRunner runner,
    int gen, {
    AgentToolResult? result,
    bool stopAfterResume = false,
  }) async {
    try {
      if (result == null) {
        await runner.run();
      } else {
        await runner.resume(result, stop: stopAfterResume);
      }
    } finally {
      if (mounted && gen == _generation && identical(_agentRunner, runner)) {
        _lastAgentPromptTokenCount = runner.lastPromptTokenCount;
        setState(() {
          _agentBusy = false;
          _agentLoopStatus = null;
        });
        _queueSessionSave();
        _drainQueuedUserInput();
      }
    }
  }

  Future<void> _resumeAgentTool(
    String content, {
    required bool isError,
    bool stop = false,
  }) async {
    final runner = _agentRunner;
    final call = runner?.pendingTool;
    if (runner == null ||
        call == null ||
        runner.state != AgentRunState.paused) {
      return;
    }
    _markAgentBusy();
    await _driveAgentRunner(
      runner,
      _generation,
      stopAfterResume: stop,
      result: AgentToolResult(
        toolCallId: call.id,
        content: content,
        isError: isError,
      ),
    );
  }

  void _subscribeToRunner(AgentRunner runner, int gen) {
    _ChatMessage? response;
    AgentModelReply? latest;
    var scheduled = false;
    var revision = 0;
    runner.subscribe((event) {
      if (!mounted || gen != _generation || !identical(_agentRunner, runner)) {
        return;
      }
      switch (event) {
        case AgentResponseStarted():
          revision++;
          scheduled = false;
          response = _ChatMessage.ai(text: '')..streaming = true;
          setState(() {
            _agentLoopStatus = null;
            _messages.add(response!);
          });
        case AgentResponseUpdated(:final reply):
          latest = reply;
          if (scheduled) return;
          scheduled = true;
          final currentRevision = revision;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            scheduled = false;
            if (!mounted || gen != _generation || currentRevision != revision) {
              return;
            }
            final snapshot = latest;
            if (snapshot == null || response == null) return;
            setState(() => _renderAgentReply(response!, snapshot));
            _scrollToBottom();
          });
        case AgentResponseCompleted(:final reply, :final displayText):
          revision++;
          if (response != null) {
            setState(() {
              response!.streaming = false;
              _renderAgentReply(response!, reply);
              response!.text = displayText;
              if (reply.toolCalls.isNotEmpty) {
                _messages.add(
                  _ChatMessage.toolCalls([
                    for (final call in reply.toolCalls)
                      ToolCall(
                        id: call.id,
                        name: call.name,
                        arguments: call.arguments,
                      ),
                  ]),
                );
              }
            });
          }
        case AgentResponseDiscarded():
          revision++;
          setState(() => _messages.remove(response));
          response = null;
        case AgentStatusChanged(:final text):
          setState(() => _agentLoopStatus = text);
        case AgentNotice(:final text, :final canContinue):
          final notice = _ChatMessage.notice(text);
          setState(() {
            _messages.add(notice);
            if (canContinue) _continuableNotice = notice;
          });
        case AgentPlanUpdated(:final steps):
          _latestPlanSteps = steps;
          final text = _planMarkdown(steps);
          setState(() {
            final old = _planMessage == null
                ? -1
                : _messages.indexOf(_planMessage!);
            final next = _ChatMessage.notice(text);
            if (old >= 0) {
              _messages[old] = next;
            } else {
              _messages.add(next);
            }
            _planMessage = next;
          });
        case AgentSkillLoaded(:final id, :final description, :final loaded):
          setState(() {
            _agentLoopStatus = loaded
                ? 'Loaded skill: $id'
                : 'Skill not found: $id';
            _messages.add(
              _ChatMessage.notice(
                loaded
                    ? '**Loaded skill**: `$id` — $description'
                    : '**Skill not found**: `$id`',
              ),
            );
          });
        case AgentRunFailed(:final message):
          revision++;
          for (final m in _messages) {
            m.streaming = false;
          }
          setState(
            () => _messages.add(
              _ChatMessage.ai(text: '', error: 'Agent error: $message'),
            ),
          );
        case AgentRunEnded():
          revision++;
          if (_messages.any((m) => m.streaming)) {
            setState(() {
              for (final m in _messages) {
                m.streaming = false;
              }
            });
          }
        case AgentRunStarted():
        case AgentToolStarted():
        case AgentToolCompleted():
          break;
      }
      _scrollToBottom();
    });
  }

  void _renderAgentReply(_ChatMessage message, AgentModelReply reply) {
    message.text = LlmService.stripStreamingMarkers(reply.text);
    message.reasoning = reply.reasoning.isEmpty ? null : reply.reasoning;
    message.reasoningTokenCount = reply.reasoning.isEmpty
        ? null
        : reply.reasoningTokenCount ??
              LlmService.estimateReasoningTokenCount(reply.reasoning);
    message.hasExactReasoningTokenCount = reply.reasoningTokenCount != null;
  }

  /// Returns true iff [call] is a pure read-only operation that will neither
  /// mutate workspace/cwd state nor pause for user approval, so adjacent calls
  /// can safely run concurrently.
  bool _isConcurrentReadOnlyCall(AgentToolCall call, AgentConfig config) {
    switch (call.name) {
      case 'read_output':
      case 'grep_output':
      case 'web_search':
      case 'list_sessions':
      case 'search_sessions':
      case 'read_session':
      case 'explore':
        return true;
      case 'read_file':
      case 'grep_file':
      case 'list_dir':
      case 'glob_files':
      case 'grep_dir':
        final rawPath = call.arguments['path'];
        if (rawPath is String && rawPath.trim().isNotEmpty) {
          if (!SensitivePathPolicy.assessReadPath(rawPath).isAllowed) {
            return false;
          }
        }
        return true;
      case 'mcp':
        final serverId = call.arguments['server'];
        final toolName = call.arguments['tool'];
        if (serverId is! String || toolName is! String) return false;
        return McpService.findTool(serverId, toolName)?.readOnlyHint == true;
      case 'bash':
        final cmd = call.arguments['command'];
        if (cmd is! String || cmd.trim().isEmpty) return false;
        if (_commandMayChangeDirectory(cmd)) return false;
        if (CommandSafety.reason(cmd) != null) return false;
        if (!CommandReadOnly.isReadOnly(cmd)) return false;
        final assessment = CommandRisk.assess(
          command: cmd,
          aiLevel: call.arguments['risk_level'] as String?,
          aiReason: call.arguments['risk_reason'] as String?,
          policy: config.dangerousPolicy,
        );
        return assessment.level == CommandRiskLevel.normal;
      default:
        return false;
    }
  }

  static bool _commandMayChangeDirectory(String command) => RegExp(
    r'(?:^|[;&|\n])\s*(?:cd|pushd|popd)\b',
  ).hasMatch(command);
}
