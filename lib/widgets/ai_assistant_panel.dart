import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:io' show stdout, Directory, File, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart'
    show RenderFlex, RenderObject, ScrollDirection;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:gpt_markdown/gpt_markdown.dart';

import '../io/output_pipe.dart' show CommandResult;
import '../models/agent_config.dart';
import '../models/mcp_server_config.dart';
import '../models/skill.dart';
import '../services/command_feedback_formatter.dart';
import '../services/background_command_executor.dart'
    show CommandExecutionUpdateListener, CommandSilenceDecider;
import '../services/agent_context_budget.dart';
import '../services/agent_execution_budget.dart';
import '../services/agent_explore_subagent.dart';
import '../services/agent_hook_config.dart';
import '../services/agent_hook_runner.dart';
import '../services/agent_model.dart';
import '../services/agent_runner.dart';
import '../services/agent_task_notes.dart';
import '../services/file_backup_service.dart';
import '../services/agent_session_store.dart';
import '../services/agent_session_registry.dart';
import '../services/agent_session_read_tools.dart';
import '../services/agent_output_store.dart';
import '../services/agent_stream_client_session.dart';
import '../services/command_readonly.dart';
import '../services/command_safety.dart';
import '../services/command_risk.dart';
import '../services/secret_redactor.dart';
import '../services/sensitive_path_policy.dart';
import '../services/llm_service.dart';
import '../services/agent_tool_contract.dart';
import '../services/agent_tool_registry.dart';
import '../services/agent_image_attachment.dart';
import '../services/agent_read_tools.dart';
import '../services/file_picker_service.dart';
import '../services/file_write_service.dart';
import '../services/file_edit_service.dart';
import '../services/mcp_service.dart';
import '../utils/line_diff.dart';
import '../services/session_context.dart';
import '../services/skill_service.dart';
import '../services/web_search_service.dart';
import '../services/tool_call_display_formatter.dart';
import 'frosted_glass.dart';

// ───────────────────────────────────────────────────────────────────────────
// Part files — split out to keep this file under the project-wide 1000-line
// cap.  All five are library-private extensions / widgets / models that have
// no use outside this library; the only public surface is
// [AiAssistantOverlay] below.
// ───────────────────────────────────────────────────────────────────────────

part 'ai_assistant_panel_models.dart';
part 'ai_assistant_panel_widgets.dart';
part 'ai_assistant_panel_content.dart';
part 'ai_assistant_panel_write_card.dart';
part 'ai_assistant_panel_danger_card.dart';
part 'ai_assistant_panel_question_card.dart';
part 'ai_assistant_panel_edit_card.dart';
part 'ai_assistant_panel_tooling.dart';
part 'ai_assistant_panel_loop.dart';
part 'ai_assistant_panel_execution.dart';

const _kFgActive = Color(0xFFD4D4D4);
const _kFgInactive = Color(0xFF8E8E8E);
const _kAccent = Color(0xFF2472C8);

String get _agentBodyFontFamily =>
    Platform.isWindows ? 'Consolas' : 'JetBrainsMono';

List<String> get _agentBodyFontFallback => Platform.isWindows
    ? const ['Microsoft YaHei']
    : const ['Noto Sans Mono CJK SC', 'sans-serif'];

/// Minimum side (height when docked at bottom, width when docked right).
///
/// Sized to keep the chat list usable in both orientations:
///   • At 240 px tall the bottom panel shows ~6 chat lines + the input bar.
///   • At 240 px wide the right panel keeps the markdown code blocks from
///     wrapping every shell command across multiple lines.
const _kPanelMinExtent = 240.0;
const _kPanelDefaultFraction = 0.42; // 0.35 + 20%
const _kPanelMaxFraction = 0.6;

/// Outer gap between the AI panel card and the surrounding chrome — matches
/// `_kSftpPanelMargin` in `ssh_session_view.dart` so the two side-by-side
/// panels (SFTP card + AI card) share the same floating "card" rhythm.
const _kAiPanelMargin = 8.0;

const _commandFeedbackFormatter = CommandFeedbackFormatter();

/// Dock side for the Agent panel. Mirrors [SftpPanelPosition] so both panels
/// use the same orientation and persistence model.
enum AiPanelPosition { bottom, right }

/// Agent 面板的有状态根组件，负责把当前标签的会话、配置和工具回调传给面板内容，
/// 并协调面板显隐、停靠位置及尺寸变化。
class AiAssistantOverlay extends StatefulWidget {
  const AiAssistantOverlay({
    super.key,
    this.child,
    this.visible = true,
    this.embeddedPosition = AiPanelPosition.right,
    this.onEmbeddedPositionToggle,
    this.onExecuteAsync,
    this.agentConfig,
    this.terminalBackground,
    this.terminalLineHeight,
    this.fileSystemAdapter,
    this.fileBackupService,
    this.executionEnvironment,
    this.initialPosition = AiPanelPosition.right,
    this.initialSize,
    this.onLayoutChanged,
    this.sessionRegistry,
  });

  /// 终端内容。为 `null` 时进入嵌入模式：只渲染 Agent 面板本身，不再自带分栏、
  /// 拖拽手柄和显隐逻辑（桌面端由 FeaturePanelHost 承载）。
  final Widget? child;
  final bool visible;

  /// 嵌入模式下用于显示位置切换图标的停靠方向。
  final AiPanelPosition embeddedPosition;

  /// 嵌入模式下点击位置切换按钮的回调。
  final VoidCallback? onEmbeddedPositionToggle;

  /// Execute a command in the Agent's background process and return its
  /// captured stdout/stderr and exit code.
  final Future<CommandResult?> Function(
    String cmd, {
    bool Function()? isCancelled,
    CommandExecutionUpdateListener? onUpdate,
    CommandSilenceDecider? onSilence,
  })?
  onExecuteAsync;

  /// Agent provider configuration.
  final AgentConfig? agentConfig;

  /// The active terminal pane's background color, used as the surface fill
  /// for ```bash ``` code blocks rendered inside AI replies so the chat
  /// transcript visually matches the terminal it sits next to.  Null
  /// falls back to a neutral subtle dark surface.
  final Color? terminalBackground;

  /// The user's configured terminal line-height (`TerminalSettings.lineHeight`,
  /// default 1.2).  We mirror the same value in markdown-rendered AI replies
  /// so prose AND code blocks pack their lines at the same density as the
  /// terminal pane next door — a fixed `height: 1.5` here was visibly airier
  /// than the terminal at 1.2.  Null falls back to 1.2.
  final double? terminalLineHeight;

  /// File-system backend used by the agent's `[WRITE_FILE_BEGIN]` /
  /// `[WRITE_FILE_END]` tool to materialise proposed file writes.
  ///
  ///   • LOCAL tabs pass [LocalFileSystemAdapter] — writes land on
  ///     the host running ssterm via `dart:io` with atomic temp+rename.
  ///   • SSH tabs pass [SftpFileSystemAdapter] wrapping `tab.sftp` —
  ///     writes go over the existing SFTP channel.
  ///   • Tabs without a usable filesystem (Settings, connecting, …)
  ///     pass null; the panel intercepts the marker and replies with a
  ///     `[File write failed] reason: notSupported` envelope instead.
  ///
  /// Reconstructed by the host on every build so a tab switch
  /// immediately swaps the adapter the next Apply click will use.
  final FileSystemAdapter? fileSystemAdapter;

  /// Saves the previous version of a file before an approved write or edit
  /// overwrites it. Null uses the default store under `~/.ssterm/backups`.
  final FileBackupService? fileBackupService;

  /// Per-tab command environment supplied to the first agent turn. This is
  /// distinct from the OS that runs the Flutter UI (for example, WSL on a
  /// Windows host).
  final String? executionEnvironment;

  /// Initial dock side — restored from [AppConfig.agentPosition] on app
  /// launch.  The user can flip this from the in-panel toggle, which
  /// fires [onLayoutChanged] so the new value persists.
  final AiPanelPosition initialPosition;

  /// Initial pixel extent of the panel along its dock axis (height when
  /// docked at the bottom, width when docked at the right).  Null falls
  /// back to [_kPanelDefaultFraction] of the available extent.
  final double? initialSize;

  /// Fires whenever the user drags the resize handle OR flips the dock
  /// side via the toggle button.  Hosts wire this to
  /// [AppConfig.agentPosition] / [AppConfig.agentSize] + `save()` so the
  /// layout sticks across launches.
  final void Function(AiPanelPosition position, double? size)? onLayoutChanged;

  /// Overrides session persistence for isolated widget tests.
  final AgentSessionRegistry? sessionRegistry;

  @override
  State<AiAssistantOverlay> createState() => _AiAssistantOverlayState();
}

class _AiAssistantOverlayState extends State<AiAssistantOverlay> {
  // Dock side + custom drag-resized extent.  Initialised in [initState]
  // from the host's persisted values; subsequent mutations notify the
  // host via `widget.onLayoutChanged` so the new value rides into config.
  bool get _embedded => widget.child == null;
  late AiPanelPosition _position;
  double? _customPanelSize;
  final ValueNotifier<int> _slashMenuLayoutRevision = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    SkillService.startupReady.then((_) {
      if (!mounted) return;
      setState(() {});
    });
    _position = widget.initialPosition;
    _customPanelSize = widget.initialSize;
    _sessionRegistry = widget.sessionRegistry ?? AgentSessionRegistry();
    final sessionId = _sessionRegistry.newSessionId();
    _sessionStore = _storeFor(sessionId);
    _outputStore = AgentOutputStore(sessionId: _sessionStore.sessionId);
  }

  AgentSessionStore _storeFor(String sessionId) {
    final idx = _sessionRegistry.indexFile;
    return AgentSessionStore(
      file: idx == null ? null : File('${idx.parent.path}/$sessionId.json'),
      sessionId: sessionId,
    );
  }

  final _agentController = TextEditingController();
  final _scrollController = ScrollController();
  var _followLatestTranscript = true;
  var _scrollAnimationGeneration = 0;
  final _agentMessages = <_ChatMessage>[];
  var _agentBusy = false;
  var _autoExecute = false;
  String? _agentLoopStatus;
  AgentRunner? _agentRunner;

  /// The chat entry showing the model's current `update_plan` checklist.
  _ChatMessage? _planMessage;
  List<AgentPlanStep> _latestPlanSteps = const [];

  /// The stop notice that currently offers a Continue button, if any.
  _ChatMessage? _continuableNotice;
  int _generation = 0;

  /// The `_QuestionProposal` currently awaiting an answer (option tap OR
  /// custom "Other" text via the main chat input), or null when no
  /// `ask_user_question` card is pending.  Set when the card appears
  /// (see `ai_assistant_panel_loop.dart`'s `ask_user_question`
  /// interception) and cleared the moment it's answered or goes stale
  /// (see `_decideQuestionProposal` in `ai_assistant_panel_tooling.dart`).
  _QuestionProposal? _pendingQuestionProposal;
  _DangerProposal? _pendingDangerProposal;

  /// Pending write/edit proposals, kept so `_agentEngaged` can treat the
  /// "paused for Apply/Reject" state as still busy.  These two are NOT
  /// awaited in place (unlike danger/question proposals). The runner pauses,
  /// so `_agentBusy` drops to false while the card is up.
  _WriteProposal? _pendingWriteProposal;
  _EditProposal? _pendingEditProposal;

  /// User messages typed while the agent is engaged.  FIFO — each drains
  /// into its own agent turn once the current turn fully completes (see
  /// `_drainQueuedUserInput`), instead of interrupting the in-flight turn.
  final List<({String text, List<AgentImageAttachment> images})>
  _pendingUserInput = [];
  final List<AgentImageAttachment> _pendingImages = [];

  /// Whether the agent is actively running OR paused on a user decision
  /// (write/edit proposal).  While true, new input is queued rather than
  /// interrupting the current turn.
  bool get _agentEngaged =>
      _agentBusy ||
      _pendingWriteProposal != null ||
      _pendingEditProposal != null;

  /// Focus target for the agent-mode chat `TextField`, used ONLY to
  /// hand focus back to the input when the user taps "Other" on a
  /// pending question card — see `_beginCustomQuestionAnswer`.
  final _agentInputFocusNode = FocusNode();

  /// Monotonic counter for the user-message-driven agent turns within
  /// this process. Used as the `t=N` prefix on every `[agent] iter=…`
  /// log line so consecutive turns are visually distinguishable in
  /// `flutter run` output (each new user message bumps the counter,
  /// while each LLM iteration WITHIN that turn shares it).  Without
  /// this you can't tell whether `iter=1 start history=5` is the start
  /// of a new turn or a retry of the previous one.
  int _agentTurnSeq = 0;

  // Conversation history for agent mode (preserved across messages).
  final _conversationHistory = AgentConversationHistory();
  int? _lastAgentPromptTokenCount;
  late final AgentSessionRegistry _sessionRegistry;
  AgentSessionLease? _sessionLease;
  var _sessionNeedsTitle = true;
  late AgentSessionStore _sessionStore;
  late AgentOutputStore _outputStore;
  final AgentConcurrencyLimiter _exploreIoLimiter = AgentConcurrencyLimiter(3);
  late final AgentHookRunner _hookRunner = AgentHookRunner.fromStore(
    AgentHookConfigStore(),
    log: (msg) => _logAgent('hook $msg'),
  );
  Future<void> _pendingSessionWrite = Future.value();

  TextEditingController get _textController => _agentController;

  List<_ChatMessage> get _messages => _agentMessages;

  @override
  void dispose() {
    _generation++;
    _agentRunner?.cancel();
    _agentRunner = null;
    _planMessage = null;
    _cancelPendingAgentPrompts();
    if (_conversationHistory.isNotEmpty) {
      _queueSessionSave();
    }
    final leaseToRelease = _sessionLease;
    _sessionLease = null;
    if (leaseToRelease != null) {
      unawaited(
        _pendingSessionWrite
            .catchError((_) {})
            .whenComplete(() => leaseToRelease.release()),
      );
    }
    _agentController.dispose();
    _scrollController.dispose();
    _agentInputFocusNode.dispose();
    _slashMenuLayoutRevision.dispose();
    super.dispose();
  }

  Future<void> _createNewSession() async {
    await _activateSessionState(
      sessionId: _sessionRegistry.newSessionId(),
      restore: false,
    );
  }

  Future<void> _continueSession() async {
    final sessions = await _sessionRegistry.listAll(
      excludeSessionId: _sessionStore.sessionId,
    );
    if (!mounted) return;
    final selected = await showDialog<AgentSessionDescriptor>(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: _SessionPicker(
          sessions: sessions,
          onReadSnapshot: _sessionRegistry.readSnapshot,
          onDelete: _deleteAvailableSession,
        ),
      ),
    );
    if (selected == null || !mounted) return;
    try {
      final lease = await _sessionRegistry.acquire(selected.id);
      if (!mounted) {
        await lease.release();
        return;
      }
      await _activateSession(lease, restore: true);
    } on AgentSessionUnavailableException {
      if (!mounted) return;
      setState(() {
        _messages.add(
          _ChatMessage.notice('That session was opened in another Agent tab.'),
        );
      });
    }
  }

  Future<void> _deleteAvailableSession(AgentSessionDescriptor session) async {
    try {
      await _sessionRegistry.delete(session.id);
    } on AgentSessionUnavailableException {
      if (!mounted) return;
      setState(() {
        _messages.add(
          _ChatMessage.notice('That session was opened in another Agent tab.'),
        );
      });
      rethrow;
    }
  }

  Future<void> _activateSession(
    AgentSessionLease lease, {
    required bool restore,
  }) => _activateSessionState(
    sessionId: lease.session.id,
    lease: lease,
    restore: restore,
  );

  Future<void> _activateSessionState({
    required String sessionId,
    AgentSessionLease? lease,
    required bool restore,
  }) async {
    final previous = _sessionLease;
    _pendingUserInput.clear();
    _pendingImages.clear();
    _pendingWriteProposal = null;
    _pendingEditProposal = null;
    if (_agentBusy || _agentRunner?.state == AgentRunState.paused) {
      _cancelAgent();
    } else if (_conversationHistory.isNotEmpty) {
      _queueSessionSave();
    }
    final previousWrite = _pendingSessionWrite;
    _sessionLease = lease;
    _sessionStore = _storeFor(sessionId);
    _outputStore = AgentOutputStore(sessionId: sessionId);
    _sessionNeedsTitle = lease == null || lease.session.title == 'New session';
    setState(() {
      _messages.clear();
      _continuableNotice = null;
      _textController.clear();
      _conversationHistory.clear();
      _latestPlanSteps = const [];
      _lastAgentPromptTokenCount = null;
      _agentLoopStatus = null;
    });
    if (restore) await _restoreSession();
    await previousWrite.catchError((_) {});
    await previous?.release();
  }

  void _cancelAgent() {
    _continuableNotice = null;
    _generation++;
    _agentRunner?.cancel();
    _agentRunner = null;
    _planMessage = null;
    _cancelPendingAgentPrompts();
    // If the turn was interrupted between the model emitting a native tool
    // call and the loop recording its result, the conversation history ends
    // on a dangling `assistantToolCalls` item.  Backfill a synthetic tool
    // result so the next provider request doesn't 400 on "tool_use requires
    // a tool_result" (Anthropic) / "assistant tool_calls requires a tool
    // message" (OpenAI).
    _completeInterruptedToolCalls();

    _pendingWriteProposal = null;
    _pendingEditProposal = null;
    setState(() {
      _agentBusy = false;
      _agentLoopStatus = null;
      // A pending ask_user_question card's `await` would otherwise
      // leak forever once the loop that owns it has been abandoned —
      // force it to its stale terminal state here, same idea as the
      // lazy staleness check `_decideQuestionProposal` runs when a
      // card IS clicked after the fact, just done eagerly on cancel.
      _pendingQuestionProposal = null;
      // Flip any still-running command card to a terminal "stopped" state.
      // The loop's post-execute `commandRunning = false` assignment is
      // skipped on the cancel path (gen != _generation returns before it),
      // which would otherwise leave the card frozen at "运行中" forever.
      for (final message in _messages) {
        // 被取消的回复不会再收到完成事件，等待圆点要在这里停掉。
        message.streaming = false;
        if (message.isSystem && message.commandRunning == true) {
          message.commandRunning = false;
          message.commandExitCode = null;
        }
        // Same for an approved-but-still-executing danger card: its
        // "RUNNING…" badge would otherwise stick forever.
        final danger = message.dangerProposal;
        if (danger != null && danger.state == _DangerProposalState.running) {
          danger.state = _DangerProposalState.stopped;
        }
      }
    });
    _queueSessionSave();
    // The user may have queued input while the cancelled turn was running —
    // hand it back off now that the turn is fully torn down.
    _drainQueuedUserInput();
  }

  void _cancelPendingAgentPrompts() {
    final pendingQuestion = _pendingQuestionProposal;
    if (pendingQuestion != null && !pendingQuestion.decision.isCompleted) {
      pendingQuestion.state = _QuestionProposalState.stale;
      pendingQuestion.decision.complete(null);
    }
    _pendingQuestionProposal = null;

    final pendingDanger = _pendingDangerProposal;
    if (pendingDanger != null && !pendingDanger.decision.isCompleted) {
      pendingDanger.state = _DangerProposalState.rejected;
      pendingDanger.decision.complete((approved: false, reason: null));
    }
    _pendingDangerProposal = null;
  }

  /// True when the selected model can take image input (or none is selected
  /// yet, in which case the request path reports the real problem).
  bool get _modelSupportsImages {
    final config = widget.agentConfig;
    final provider = config?.current;
    final model = config?.resolvedModel;
    if (provider == null || model == null) return true;
    return LlmService.supportsImageInput(provider, model);
  }

  void _showNoImageSupport() {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'The selected model does not support image input. '
          'Switch to a vision-capable model to attach images.',
        ),
      ),
    );
  }

  Future<void> _send() async {
    final text = _textController.text.trim();
    if (text.isEmpty && _pendingImages.isEmpty) return;
    if (_pendingImages.isNotEmpty && !_modelSupportsImages) {
      _showNoImageSupport();
      return;
    }
    final images = List<AgentImageAttachment>.unmodifiable(_pendingImages);

    // If a question-proposal card is waiting on an answer (option tap
    // OR the "Other" custom-text path), whatever the user just typed
    // IS that answer — route it to the pending proposal instead of
    // falling through to slash commands or a brand-new agent turn.
    // `_pendingQuestionProposal` is only ever non-null while a card is
    // genuinely pending or awaiting custom text (see
    // `_decideQuestionProposal`, which clears it the moment an answer
    // is recorded), so no extra state check is needed here.
    final pendingQuestion = _pendingQuestionProposal;
    if (pendingQuestion != null) {
      _textController.clear();
      _decideQuestionProposal(pendingQuestion, answer: text);
      _scrollToBottom();
      return;
    }

    // Intercept slash-commands BEFORE the LLM / shell receives anything.
    // Returning true means "fully handled — do not fall through to send".
    if (await _handleSlashCommand(text)) return;

    // While the agent is engaged (streaming, executing a tool, or paused on a
    // write/edit proposal), queue the input for the next round instead of
    // interrupting the in-flight turn.  The queued text becomes a fresh turn
    // once the current turn fully completes — see `_drainQueuedUserInput`.
    if (_agentEngaged) {
      _pendingUserInput.add((text: text, images: images));
      _textController.clear();
      setState(() {
        _messages.add(_ChatMessage.user(text, images: images));
        _pendingImages.clear();
      });
      _scrollToBottom();
      return;
    }

    final now = DateTime.now();
    setState(() {
      _messages.add(_ChatMessage.user(text, images: images, timestamp: now));
      _pendingImages.clear();
    });
    _textController.clear();
    _nameSessionFrom(text);
    _agentRespond(text, images: images, timestamp: now);
    _scrollToBottom();
  }

  Future<void> _addImageAttachment() async {
    if (!_modelSupportsImages) {
      _showNoImageSupport();
      return;
    }
    final path = await FilePickerService.pickImageFile();
    if (path == null || !mounted) return;
    try {
      final image = await AgentImageAttachmentReader.read(path: path);
      if (!mounted) return;
      setState(() => _pendingImages.add(image));
    } on AgentImageAttachmentException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  String _sessionTitleFrom(String text) {
    final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.isEmpty) return 'New session';
    return normalized.length <= 56
        ? normalized
        : '${normalized.substring(0, 56)}…';
  }

  void _nameSessionFrom(String text) {
    if (!_sessionNeedsTitle) return;
    _sessionNeedsTitle = false;
    final title = _sessionTitleFrom(text);
    final sessionId = _sessionStore.sessionId;
    _pendingSessionWrite = _pendingSessionWrite
        .then((_) => _ensureRegisteredSession(sessionId, title: title))
        .catchError((_) {});
  }

  Future<void> _ensureRegisteredSession(
    String sessionId, {
    String? title,
    bool touchWhenPresent = true,
  }) async {
    final existingLease = _sessionLease;
    if (existingLease != null && existingLease.session.id == sessionId) {
      if (touchWhenPresent) {
        await _sessionRegistry.touch(sessionId, title: title);
      }
      return;
    }
    try {
      final lease = await _sessionRegistry.createAndAcquire(
        sessionId: sessionId,
        title: title ?? 'New session',
      );
      if (!mounted || _sessionStore.sessionId != sessionId) {
        await lease.release();
        return;
      }
      _sessionLease = lease;
    } on AgentSessionUnavailableException {
      // Session already exists in registry (e.g. concurrent retry).
      if (touchWhenPresent) {
        try {
          await _sessionRegistry.touch(sessionId, title: title);
        } catch (_) {}
      }
    } catch (_) {
      // Keep the current draft retryable on the next turn if the registry
      // cannot be written (for example, a transient I/O failure).
      if (mounted && _sessionStore.sessionId == sessionId) {
        _sessionNeedsTitle = true;
      }
    }
  }

  /// Slash-command dispatcher.  Returns `true` when the input was a
  /// recognised command and was fully handled here — in that case the
  /// caller MUST NOT forward the text to the LLM or the terminal.
  ///
  /// Currently supports:
  ///   /clear, /reset — wipe the current chat (see `_clearChat`).
  ///   /new           — create a new Agent session.
  ///   /help, /?              — show the command list (see `_showHelp`).
  ///   /commands      — show actions currently available to this Agent.
  ///   /skills        — show enabled Skill playbooks.
  ///   `/<skill-id> <task>` — load an enabled Skill for one task.
  ///
  /// Slash-commands are matched case-insensitively on the WHOLE trimmed
  /// input — `/clear`, `/CLEAR`, `/clear   ` all match, but
  /// `/clear something` does NOT (we treat that as a real prompt the
  /// user typed, in case they're talking ABOUT the command).
  Future<bool> _handleSlashCommand(String text) async {
    final cmd = text.toLowerCase();
    final skillMatch = RegExp(
      r'^/([a-z0-9_-]+)(?:\s+(.*))?$',
      caseSensitive: false,
    ).firstMatch(text);
    switch (cmd) {
      case '/clear':
      case '/reset':
        _clearChat();
        return true;
      case '/new':
        _createNewSession();
        return true;
      case '/help':
      case '/?':
        _showHelp();
        return true;
      case '/commands':
        _showCapabilities(showSkills: false);
        return true;
      case '/skills':
        await SkillService.startupReady;
        _showCapabilities(showSkills: true);
        return true;
      default:
        if (skillMatch == null) return false;
        await SkillService.startupReady;
        final id = skillMatch.group(1)!;
        final enabled = SkillService.filterEnabled(
          widget.agentConfig?.enabledSkills,
        );
        if (!enabled.any((skill) => skill.id == id)) return false;
        await _runSelectedSkill(id, skillMatch.group(2)?.trim() ?? '');
        return true;
    }
  }

  Future<void> _runSelectedSkill(String id, String task) async {
    final config = widget.agentConfig;
    final enabled = SkillService.filterEnabled(config?.enabledSkills);
    final skill = enabled.where((skill) => skill.id == id).firstOrNull;
    if (skill == null) {
      setState(
        () =>
            _messages.add(_ChatMessage.notice('**Skill unavailable**: `$id`')),
      );
      return;
    }
    if (task.isEmpty) {
      setState(() {
        _messages.add(
          _ChatMessage.notice('Add a task after `/$id`, then send it.'),
        );
      });
      return;
    }
    final body = await SkillService.loadBody(id);
    if (!mounted) return;
    if (body == null) {
      setState(
        () =>
            _messages.add(_ChatMessage.notice('**Skill unavailable**: `$id`')),
      );
      return;
    }
    final userText = '/$id $task';
    setState(() {
      _messages.add(_ChatMessage.user(userText));
      _messages.add(
        _ChatMessage.notice('**Loaded skill**: `$id` — ${skill.description}'),
      );
      _textController.clear();
    });
    _nameSessionFrom(task);
    _conversationHistory.add(
      AgentConversationItem.text(
        role: 'user',
        content: '[Skill loaded: $id]\n\n$body',
      ),
    );
    _agentRespond(task);
    _scrollToBottom();
  }

  /// Wipe the current mode's transcript, conversation history, and
  /// loop status.  Cancels any in-flight agent stream so cleared state
  /// stays cleared instead of being clobbered by late stream chunks.
  void _clearChat() {
    // Drop queued input and pending write/edit proposals BEFORE cancelling
    // the in-flight turn — otherwise `_cancelAgent`'s tail drain would
    // resurrect a queued message on the freshly cleared chat.
    _pendingUserInput.clear();
    _pendingImages.clear();
    _pendingWriteProposal = null;
    _pendingEditProposal = null;
    if (_agentBusy || _agentRunner?.state == AgentRunState.paused) {
      _cancelAgent();
    }
    setState(() {
      _messages.clear();
      _continuableNotice = null;
      _textController.clear();
      // Conversation history feeds the LLM context — wiping the visible
      // transcript without wiping this would leave the AI "remembering"
      // the previous task on the next prompt, which is surprising.
      _conversationHistory.clear();
      _latestPlanSteps = const [];
      _lastAgentPromptTokenCount = null;
      _agentLoopStatus = null;
      // No per-conversation skill bookkeeping to reset anymore — the
      // catalogue lives inside the system prompt (see
      // [LlmService._buildSkillsBlock]) so a wipe of conversation
      // history doesn't lose any skill visibility.
    });
    final sessionStore = _sessionStore;
    final outputStore = _outputStore;
    _pendingSessionWrite = _pendingSessionWrite
        .then((_) async {
          await sessionStore.clear();
          await outputStore.clear();
        })
        .catchError((_) {});
  }

  Future<void> _restoreSession() async {
    final result = await _sessionStore.load();
    if (!mounted || _conversationHistory.isNotEmpty) return;
    final snapshot = result.snapshot;
    if (snapshot == null || snapshot.items.isEmpty) return;
    final stateBlock = snapshot.restoredStateBlock();
    final restoredPlan = [
      for (final step in snapshot.plan)
        AgentPlanStep(step['step'] ?? '', step['status'] ?? 'pending'),
    ];
    setState(() {
      _conversationHistory.addAll(
        snapshot.items.map((item) => item.toConversationItem()),
      );
      if (stateBlock != null) {
        _conversationHistory.add(
          AgentConversationItem.text(role: 'user', content: stateBlock),
        );
      }
      for (final item in snapshot.items) {
        _messages.add(
          item.role == 'user'
              ? _ChatMessage.user(
                  item.content,
                  timestamp: item.timestamp,
                  omitTimestamp: item.timestamp == null,
                )
              : _ChatMessage.ai(
                  text: item.content,
                  timestamp: item.timestamp,
                  omitTimestamp: item.timestamp == null,
                ),
        );
      }
      if (restoredPlan.isNotEmpty) {
        _latestPlanSteps = restoredPlan;
        final planCard = _ChatMessage.notice(
          _AiAgentLoopExt._planMarkdown(restoredPlan),
        );
        _messages.add(planCard);
        _planMessage = planCard;
      }
      _messages.add(
        _ChatMessage.notice(
          'Restored the previous idle Agent transcript. No command or approval was resumed.',
        ),
      );
    });
  }

  void _queueSessionSave() {
    if (_conversationHistory.isEmpty) return;
    final sessionStore = _sessionStore;
    final sessionId = sessionStore.sessionId;
    final planSteps = _agentRunner?.plan.isNotEmpty == true
        ? _agentRunner!.plan
        : _latestPlanSteps;
    final snapshot = AgentSessionSnapshot.fromHistory(
      sessionId: sessionId,
      history: _conversationHistory,
      plan: [
        for (final step in planSteps)
          {'step': step.step, 'status': step.status},
      ],
    );
    if (snapshot.items.isEmpty &&
        snapshot.plan.isEmpty &&
        snapshot.toolHistory.isEmpty) {
      return;
    }
    final fallbackTitle = snapshot.items
        .where((item) => item.role == 'user')
        .map((item) => _sessionTitleFrom(item.content))
        .firstOrNull;
    _pendingSessionWrite = _pendingSessionWrite
        .then((_) async {
          await _ensureRegisteredSession(
            sessionId,
            title: _sessionLease == null ? fallbackTitle : null,
            touchWhenPresent: false,
          );
          await sessionStore.save(snapshot);
          try {
            await _sessionRegistry.touch(sessionId);
          } catch (_) {}
        })
        .catchError((_) {});
  }

  /// Backfill a synthetic `tool_result` for the conversation history's
  /// trailing `assistantToolCalls` item (if any), so an interrupted turn
  /// leaves the transcript valid for the next provider request.
  ///
  /// Called from `_cancelAgent` right before the in-flight stream/session is
  /// torn down.  When the interruption lands between "model emitted native
  /// tool calls" and "loop recorded their results", history ends on a
  /// dangling assistant-tool-calls item with no following tool result — which
  /// Anthropic rejects ("tool_use requires a tool_result") and OpenAI rejects
  /// ("assistant tool_calls must be followed by a tool message").  Injecting
  /// an `isError` result keeps the transcript alternating and each tool call
  /// answered.
  void _completeInterruptedToolCalls() {
    if (_conversationHistory.isEmpty) return;
    final last = _conversationHistory.last;
    if (last.toolCalls.isEmpty) return;
    _conversationHistory.add(
      AgentConversationItem.toolResults([
        for (final call in last.toolCalls)
          AgentToolResult(
            toolCallId: call.id,
            content: '[Tool interrupted by user]',
            isError: true,
          ),
      ]),
    );
  }

  /// Dequeue the next queued user message and start a fresh agent turn for
  /// it.  No-op while the agent is still engaged or nothing is queued.
  void _drainQueuedUserInput() {
    if (!mounted || _agentEngaged || _pendingUserInput.isEmpty) return;
    final next = _pendingUserInput.removeAt(0);
    _agentRespond(next.text, images: next.images);
  }

  /// Append a `/help` info banner to the visible chat WITHOUT pushing
  /// it into `_conversationHistory` — the LLM doesn't need to see help
  /// text in its context window.
  ///
  /// The body is markdown; it renders through `_buildMarkdown` so
  /// inline code and bold formatting work the same way as AI replies.
  ///
  /// IMPORTANT: when adding a new slash-command in `_handleSlashCommand`,
  /// add a row here too.  Two-place maintenance is unavoidable since
  /// the dispatcher needs lowercase exact-string keys while the help
  /// text needs human-readable descriptions — but they're both right
  /// here, side by side, so drift is easy to spot in code review.
  void _showHelp() {
    const helpText = '''
**Slash commands**

- `/clear`, `/reset`, `/new` — wipe the chat and the AI's memory of this conversation.
- `/help`, `/?` — show this list.
- `/commands` — show the Agent actions available in this tab.
- `/skills` — show enabled Skill playbooks.
- `/<skill-id> <task>` — load an enabled Skill, then run the task with it.

**Tips**

- Toggle **Auto-execute** to let the agent run commands automatically and iterate on the results.
- Type a real prompt to talk to the agent. Anything that doesn't start with a recognised `/command` is sent to the LLM as-is.
''';
    setState(() {
      _messages.add(_ChatMessage.notice(helpText));
      _textController.clear();
    });
    _scrollToBottom();
  }

  /// List only capabilities available to this panel right now.  Unlike the
  /// system prompt's catalogue, this is a user-facing, bounded explanation;
  /// it never exposes full Skill bodies or asks the model to infer settings.
  void _showCapabilities({required bool showSkills}) {
    final config = widget.agentConfig;
    final enabledSkills = SkillService.filterEnabled(config?.enabledSkills);
    final lines = <String>[];
    if (showSkills) {
      lines.add('**Enabled Skills (${enabledSkills.length})**');
      if (enabledSkills.isEmpty) {
        lines.add(
          'No Skills are enabled. Enable or install them in Agent settings.',
        );
      } else {
        for (final skill in enabledSkills) {
          lines.add('- `${skill.id}` — ${skill.description}');
        }
      }
      lines.add(
        '\nUse a real task prompt; the Agent loads a matching Skill automatically.',
      );
    } else {
      lines.add('**Available Agent actions**');
      lines.add(
        '- Shell commands${widget.onExecuteAsync == null ? ' — unavailable in this tab' : ''}',
      );
      lines.add('- Attach an image');
      if (config?.fileWriteEnabled != false &&
          widget.fileSystemAdapter != null) {
        lines.add(
          '- Read, create, and edit files (changes require your approval)',
        );
      }
      if (config?.webSearchEnabled == true) lines.add('- Web search');
      if (config?.mcpEnabled == true) lines.add('- Enabled MCP tools');
      lines.add(
        '- Skill playbooks — ${enabledSkills.length} enabled; type `/skills` for details',
      );
      lines.add(
        '\nShell commands are discovered from the active environment, so ask for the command you need rather than relying on a fixed list.',
      );
    }
    setState(() {
      _messages.add(_ChatMessage.notice(lines.join('\n')));
      _textController.clear();
    });
    _scrollToBottom();
  }

  void _scrollToBottom() {
    // Capture this before the next frame expands the transcript. Checking in
    // the post-frame callback would see the new max extent and mistake newly
    // appended content for a user scroll-away from the bottom.
    final isAtBottom =
        !_scrollController.hasClients ||
        _scrollController.position.maxScrollExtent -
                _scrollController.position.pixels <=
            24;
    // Scrolling back down to the bottom resumes following.  We deliberately
    // do NOT pause following here when the view is away from the bottom:
    // programmatic growth (an empty assistant card, a status line) creates
    // transient gaps that would otherwise be misread as a user scroll-away
    // and permanently disable following.  Only genuine user scrolls (the
    // UserScrollNotification → _pauseFollowingLatestTranscript path) pause it.
    if (isAtBottom) _followLatestTranscript = true;
    if (!_followLatestTranscript) return;

    final animationGeneration = ++_scrollAnimationGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // `hasClients` alone is NOT sufficient — the controller can still
      // be alive on a disposed State (e.g. the user closed the panel
      // mid-stream).  Always re-check `mounted` first so we never call
      // animateTo on a disposed ScrollController.
      if (!mounted || animationGeneration != _scrollAnimationGeneration) {
        return;
      }
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _pauseFollowingLatestTranscript() {
    _followLatestTranscript = false;
    _scrollAnimationGeneration++;
  }

  /// Resolve the panel's extent along its dock axis (height when docked
  /// bottom, width when docked right).  Clamps any persisted custom size
  /// to the current viewport so a window resized smaller can't leave the
  /// panel inflated past [_kPanelMaxFraction].
  double _panelExtent(BoxConstraints constraints) {
    final total = _position == AiPanelPosition.right
        ? constraints.maxWidth
        : constraints.maxHeight;
    final maxSide = (total * _kPanelMaxFraction).clamp(
      _kPanelMinExtent,
      double.infinity,
    );
    if (_customPanelSize != null) {
      return _customPanelSize!.clamp(_kPanelMinExtent, maxSide);
    }
    return (total * _kPanelDefaultFraction).clamp(_kPanelMinExtent, maxSide);
  }

  /// Flip dock side and clear the custom size so the new orientation
  /// starts at its default fraction (a width that fits the default % of
  /// the window often makes a poor height, and vice versa — picking a fresh
  /// default avoids the "thin slit" failure mode on rotation).
  void _togglePosition() {
    setState(() {
      _position = _position == AiPanelPosition.right
          ? AiPanelPosition.bottom
          : AiPanelPosition.right;
      _customPanelSize = null;
    });
    widget.onLayoutChanged?.call(_position, null);
  }

  /// Agent 面板内容（含自带的卡片外观）。浮层模式与嵌入功能区模式共用。
  Widget _buildPanelContent(
    AiPanelPosition position,
    VoidCallback onPositionToggle,
  ) {
    return _AiPanelContent(
      flat: _embedded,
      busy: _agentBusy,
      autoExecute: _autoExecute,
      loopStatus: _agentLoopStatus,
      messages: _messages,
      textController: _textController,
      agentInputFocusNode: _agentInputFocusNode,
      scrollController: _scrollController,
      onTranscriptUserScroll: _pauseFollowingLatestTranscript,
      onSend: _send,
      pendingImages: _pendingImages,
      onAddImage: _addImageAttachment,
      onRemoveImage: (image) => setState(() => _pendingImages.remove(image)),
      onStop: _cancelAgent,
      enabledSkills: SkillService.filterEnabled(
        widget.agentConfig?.enabledSkills,
      ),
      layoutRevision: _slashMenuLayoutRevision,
      queuedCount: _pendingUserInput.length,
      onAutoExecuteChanged: (v) => setState(() => _autoExecute = v),
      continuableNotice: _agentEngaged ? null : _continuableNotice,
      onContinue: _continueAgent,
      // Mirror `AgentConfig.markdownEnabled`'s true default so the
      // very first frame (before agentConfig has been wired in)
      // doesn't flash plain-text rendering and then "snap" to
      // markdown on the next rebuild.
      markdownEnabled: widget.agentConfig?.markdownEnabled ?? true,
      terminalBackground: widget.terminalBackground,
      terminalLineHeight: widget.terminalLineHeight,
      onWriteProposalDecision: _decideWriteProposal,
      onEditProposalDecision: _decideEditProposal,
      onDangerProposalDecision: _decideDangerProposal,
      onQuestionProposalDecision: _decideQuestionProposal,
      onQuestionProposalOther: _beginCustomQuestionAnswer,
      hasPendingQuestion: _pendingQuestionProposal != null,
      position: position,
      onClear: _clearChat,
      onNewSession: () => _createNewSession(),
      onContinueSession: () => _continueSession(),
      onPositionToggle: onPositionToggle,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 嵌入模式（桌面端功能区）：只渲染面板内容，布局与尺寸由 FeaturePanelHost 负责。
    if (_embedded) {
      return _buildPanelContent(
        widget.embeddedPosition,
        widget.onEmbeddedPositionToggle ?? () {},
      );
    }
    if (!widget.visible) return widget.child!;

    // Paint a fill BEHIND the floating card so the 8 px margin strip
    // around the panel reads as the same surface as the card itself.
    //
    // We deliberately use `widget.terminalBackground` (= the active
    // terminal theme's chromeBackground — same colour the Scaffold,
    // tab bar, and TerminalView use) rather than `AppColors.popup`.
    // Why: `AppColors.popup` is derived from `chromeTabSelected`,
    // which lifts the base chromeBackground by ~16 % toward white —
    // a deliberate tint for menus and dialogs that need to "lift" off
    // the terminal.  For THIS panel we want the opposite: the strip,
    // the card, AND the surrounding chrome should all read as ONE
    // contiguous surface so the rounded card looks like a clip cut
    // out of a uniform bottom region, not a tinted overlay floating
    // on a slightly different bg.  The card still reads as a card
    // because PopupSurface still draws its 1 px border + depth shadow
    // — those carry the "floating" visual without a colour shift.
    //
    // Fallbacks (in order): terminalBackground → popup → frosted
    // default.  `terminalBackground` is null on tabs without a live
    // terminal (Settings, connecting, …), where popup is a fine
    // tinted default.
    final panelBg =
        widget.terminalBackground ??
        AppColors.maybeOf(context)?.popup ??
        FrostedGlassStyle.panelFillFrosted;

    return LayoutBuilder(
      builder: (context, constraints) {
        final panelExtent = _panelExtent(constraints);
        final dockRight = _position == AiPanelPosition.right;

        // Padded card body.  The padding here IS the 8 px floating
        // margin around the rounded card — kept on the panel-card side
        // (not on the resize-handle side) so the handle sits flush
        // against the terminal pane and the user can grab the very
        // edge instead of hunting for the gap.
        final panelCard = Padding(
          padding: dockRight
              ? const EdgeInsets.fromLTRB(
                  0,
                  _kAiPanelMargin,
                  _kAiPanelMargin,
                  _kAiPanelMargin,
                )
              : const EdgeInsets.fromLTRB(
                  _kAiPanelMargin,
                  0,
                  _kAiPanelMargin,
                  _kAiPanelMargin,
                ),
          child: _buildPanelContent(_position, _togglePosition),
        );

        // Resize handle lives on the edge that abuts the terminal pane.
        //   • bottom dock → top edge,  drag UP   ⇒ taller panel
        //   • right dock  → left edge, drag LEFT ⇒ wider  panel
        //
        // Dragging towards the terminal grows the panel, so we subtract
        // the delta (positive Y/X moves away from the terminal, which
        // should SHRINK the panel) — same convention SFTP uses.
        final handle = _AiResizeHandle(
          axis: dockRight ? Axis.horizontal : Axis.vertical,
          onDrag: (d) {
            setState(() {
              final total = dockRight
                  ? constraints.maxWidth
                  : constraints.maxHeight;
              final maxSide = total * _kPanelMaxFraction;
              final current = _customPanelSize ?? panelExtent;
              _customPanelSize = (current - d).clamp(_kPanelMinExtent, maxSide);
            });
            _slashMenuLayoutRevision.value++;
            widget.onLayoutChanged?.call(_position, _customPanelSize);
          },
        );

        // Wrap the WHOLE panel area — handle + padded card — in a single
        // bg fill.  Without this, the 4 px transparent resize handle
        // would leak whatever sits behind it (Scaffold or the SFTP
        // floating overlay), showing up as a thin gap between the
        // terminal and the AI card.  Painting the same `panelBg` the
        // 8 px margin uses makes the handle area read as one contiguous
        // chrome strip with the rest of the card surround.
        final panelArea = ColoredBox(
          color: panelBg,
          child: dockRight
              ? Row(
                  children: [
                    handle,
                    Expanded(child: panelCard),
                  ],
                )
              : Column(
                  children: [
                    handle,
                    Expanded(child: panelCard),
                  ],
                ),
        );

        if (dockRight) {
          return Row(
            children: [
              Expanded(child: _buildTerminalBody()),
              SizedBox(width: panelExtent, child: panelArea),
            ],
          );
        }
        return Column(
          children: [
            Expanded(child: _buildTerminalBody()),
            SizedBox(height: panelExtent, child: panelArea),
          ],
        );
      },
    );
  }

  /// Returns the host-provided terminal unchanged. Agent commands run in a
  /// separate background process or SSH channel and never write to its PTY.
  Widget _buildTerminalBody() => widget.child!;
}

class _SessionPicker extends StatefulWidget {
  const _SessionPicker({
    required this.sessions,
    required this.onReadSnapshot,
    required this.onDelete,
  });

  final List<AgentSessionSummary> sessions;
  final Future<AgentSessionSnapshot?> Function(String sessionId) onReadSnapshot;
  final Future<void> Function(AgentSessionDescriptor session) onDelete;

  @override
  State<_SessionPicker> createState() => _SessionPickerState();
}

class _SessionPickerState extends State<_SessionPicker> {
  late List<AgentSessionSummary> _sessions;
  final _searchController = TextEditingController();
  String _query = '';
  String? _selectedId;
  AgentSessionSnapshot? _previewSnapshot;
  var _loadingPreview = false;
  var _previewGeneration = 0;
  var _narrowShowingPreview = false;
  String? _deleteError;
  String? _deletingSessionId;
  var _copiedPreview = false;

  @override
  void initState() {
    super.initState();
    _sessions = List.of(widget.sessions);
    if (_sessions.isNotEmpty) {
      _selectSession(_sessions.first.session.id);
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<AgentSessionSummary> get _filteredSessions {
    final needle = _query.trim().toLowerCase();
    if (needle.isEmpty) return _sessions;
    return _sessions
        .where((s) => s.session.title.toLowerCase().contains(needle))
        .toList(growable: false);
  }

  AgentSessionSummary? get _selectedSummary {
    if (_selectedId == null) return null;
    for (final s in _sessions) {
      if (s.session.id == _selectedId) return s;
    }
    return null;
  }

  void _selectSession(String sessionId, {bool openNarrowPreview = false}) {
    final gen = ++_previewGeneration;
    setState(() {
      _selectedId = sessionId;
      _previewSnapshot = null;
      _loadingPreview = true;
      _copiedPreview = false;
      if (openNarrowPreview) _narrowShowingPreview = true;
    });
    unawaited(_loadPreview(sessionId, gen));
  }

  Future<void> _loadPreview(String sessionId, int gen) async {
    final snapshot = await widget.onReadSnapshot(sessionId);
    if (!mounted || gen != _previewGeneration) return;
    setState(() {
      _previewSnapshot = snapshot;
      _loadingPreview = false;
    });
  }

  Future<void> _delete(AgentSessionSummary summary) async {
    if (summary.inUse) return;
    setState(() {
      _deletingSessionId = summary.session.id;
      _deleteError = null;
    });
    try {
      await widget.onDelete(summary.session);
      if (!mounted) return;
      final wasSelected = _selectedId == summary.session.id;
      setState(() {
        _sessions.removeWhere((s) => s.session.id == summary.session.id);
        if (wasSelected) {
          _selectedId = null;
          _previewSnapshot = null;
          _narrowShowingPreview = false;
        }
      });
      if (wasSelected && _filteredSessions.isNotEmpty) {
        _selectSession(_filteredSessions.first.session.id);
      }
    } on AgentSessionUnavailableException {
      if (!mounted) return;
      setState(() {
        _deleteError = 'That session was opened in another Agent tab.';
      });
    } finally {
      if (mounted) setState(() => _deletingSessionId = null);
    }
  }

  Future<void> _copyPreview() async {
    final summary = _selectedSummary;
    final snapshot = _previewSnapshot;
    if (summary == null || snapshot == null) return;
    final text = AgentSessionReadTools.formatSnapshot(
      snapshot,
      title: summary.session.title,
      inUse: summary.inUse,
      limit: snapshot.items.length.clamp(1, 64),
    );
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copiedPreview = true);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedPreview = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.maybeOf(context);
    final foreground = colors?.foreground ?? _kFgActive;
    final foregroundDim = colors?.foregroundDim ?? _kFgInactive;
    final screen = MediaQuery.sizeOf(context);
    final wide = screen.width >= 760;
    final dialogWidth = wide
        ? math.min(860.0, screen.width - 48)
        : math.min(480.0, screen.width - 24);
    final dialogHeight = math.min(600.0, screen.height - 64);

    return SizedBox(
      width: dialogWidth,
      height: dialogHeight,
      child: PopupSurface(
        color: FrostedGlassStyle.menuFillSolid,
        radius: 16,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (!wide && _narrowShowingPreview)
                    IconButton(
                      tooltip: 'Back to sessions',
                      icon: Icon(
                        Icons.arrow_back,
                        color: foregroundDim,
                        size: 18,
                      ),
                      onPressed: () =>
                          setState(() => _narrowShowingPreview = false),
                    ),
                  Expanded(
                    child: Text(
                      'Agent sessions',
                      style: TextStyle(
                        color: foreground,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: Icon(Icons.close, color: foregroundDim, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              if (_deleteError != null) ...[
                const SizedBox(height: 4),
                Text(
                  _deleteError!,
                  style: TextStyle(color: foregroundDim, fontSize: 12),
                ),
              ],
              const SizedBox(height: 8),
              Expanded(
                child: wide
                    ? Row(
                        children: [
                          SizedBox(
                            width: 280,
                            child: _buildListPane(
                              foreground: foreground,
                              foregroundDim: foregroundDim,
                              openNarrowPreview: false,
                            ),
                          ),
                          const SizedBox(width: 12),
                          VerticalDivider(
                            width: 1,
                            color: foregroundDim.withValues(alpha: 0.16),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _buildPreviewPane(
                              foreground: foreground,
                              foregroundDim: foregroundDim,
                            ),
                          ),
                        ],
                      )
                    : _narrowShowingPreview
                    ? _buildPreviewPane(
                        foreground: foreground,
                        foregroundDim: foregroundDim,
                      )
                    : _buildListPane(
                        foreground: foreground,
                        foregroundDim: foregroundDim,
                        openNarrowPreview: true,
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildListPane({
    required Color foreground,
    required Color foregroundDim,
    required bool openNarrowPreview,
  }) {
    final filtered = _filteredSessions;
    return Column(
      children: [
        TextField(
          controller: _searchController,
          onChanged: (value) => setState(() => _query = value),
          style: TextStyle(color: foreground, fontSize: 12),
          decoration: InputDecoration(
            isDense: true,
            hintText: 'Filter sessions…',
            hintStyle: TextStyle(color: foregroundDim, fontSize: 12),
            prefixIcon: Icon(Icons.search, size: 15, color: foregroundDim),
            prefixIconConstraints: const BoxConstraints(
              minWidth: 32,
              minHeight: 32,
            ),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    icon: Icon(Icons.close, size: 14, color: foregroundDim),
                    onPressed: () {
                      _searchController.clear();
                      setState(() => _query = '');
                    },
                  ),
            filled: true,
            fillColor: FrostedGlassStyle.panelFillSolid,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide.none,
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 8,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: filtered.isEmpty
              ? Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Text(
                      _sessions.isEmpty
                          ? 'No other sessions yet.'
                          : 'No matching sessions.',
                      style: TextStyle(color: foregroundDim, fontSize: 12),
                    ),
                  ),
                )
              : ListView.separated(
                  padding: EdgeInsets.zero,
                  itemCount: filtered.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (context, index) {
                    final summary = filtered[index];
                    final deleting = _deletingSessionId == summary.session.id;
                    return _SessionPickerCard(
                      summary: summary,
                      selected: _selectedId == summary.session.id,
                      deleting: deleting,
                      foreground: foreground,
                      foregroundDim: foregroundDim,
                      onSelect: () => _selectSession(
                        summary.session.id,
                        openNarrowPreview: openNarrowPreview,
                      ),
                      onDelete: () => _delete(summary),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildPreviewPane({
    required Color foreground,
    required Color foregroundDim,
  }) {
    final summary = _selectedSummary;
    if (summary == null) {
      return Center(
        child: Text(
          'Select a session to preview.',
          style: TextStyle(color: foregroundDim, fontSize: 13),
        ),
      );
    }
    final snapshot = _previewSnapshot;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                summary.session.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: foreground,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (summary.inUse) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFF38BDF8).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Text(
                  'In use · Read-only',
                  style: TextStyle(
                    color: Color(0xFF38BDF8),
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
            if (snapshot != null)
              IconButton(
                tooltip: _copiedPreview ? 'Copied' : 'Copy transcript',
                icon: Icon(
                  _copiedPreview ? Icons.check : Icons.copy_outlined,
                  size: 16,
                  color: foregroundDim,
                ),
                onPressed: _copyPreview,
              ),
          ],
        ),
        Text(
          _formatFullTimestamp(summary.session.updatedAt),
          style: TextStyle(
            color: foregroundDim,
            fontSize: 11,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 10),
        Expanded(
          child: _loadingPreview
              ? Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: foregroundDim,
                    ),
                  ),
                )
              : snapshot == null ||
                    (snapshot.items.isEmpty &&
                        snapshot.plan.isEmpty &&
                        snapshot.toolHistory.isEmpty)
              ? Center(
                  child: Text(
                    'No saved messages in this session yet.',
                    style: TextStyle(color: foregroundDim, fontSize: 12),
                  ),
                )
              : SelectionArea(
                  child: ListView(
                    padding: const EdgeInsets.only(right: 4),
                    children: [
                      if (snapshot.plan.isNotEmpty) ...[
                        _previewSectionLabel('Plan', foregroundDim),
                        const SizedBox(height: 4),
                        PopupSurface(
                          color: FrostedGlassStyle.panelFillSolid,
                          radius: 8,
                          child: Padding(
                            padding: const EdgeInsets.all(10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final step in snapshot.plan)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Text(
                                      '[${step['status'] ?? 'pending'}] ${step['step'] ?? ''}',
                                      style: TextStyle(
                                        color: foreground,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      for (final item in snapshot.items) ...[
                        _previewMessageBubble(
                          item,
                          foreground: foreground,
                          foregroundDim: foregroundDim,
                        ),
                        const SizedBox(height: 8),
                      ],
                      if (snapshot.toolHistory.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        _previewSectionLabel(
                          'Tool summaries (${snapshot.toolHistory.length})',
                          foregroundDim,
                        ),
                        const SizedBox(height: 4),
                        PopupSurface(
                          color: FrostedGlassStyle.panelFillSolid,
                          radius: 8,
                          child: Padding(
                            padding: const EdgeInsets.all(10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final line in snapshot.toolHistory)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Text(
                                      '• $line',
                                      style: TextStyle(
                                        color: foregroundDim,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (summary.inUse)
              Expanded(
                child: Text(
                  'Open in another Agent tab — read-only preview.',
                  style: TextStyle(color: foregroundDim, fontSize: 11),
                ),
              )
            else
              FilledButton.icon(
                onPressed: () => Navigator.of(context).pop(summary.session),
                icon: const Icon(Icons.play_arrow_rounded, size: 16),
                label: const Text('Continue this session'),
              ),
          ],
        ),
      ],
    );
  }

  Widget _previewSectionLabel(String label, Color dim) => Text(
    label,
    style: TextStyle(
      color: dim,
      fontSize: 11,
      fontWeight: FontWeight.w600,
    ),
  );

  Widget _previewMessageBubble(
    AgentSessionTranscriptItem item, {
    required Color foreground,
    required Color foregroundDim,
  }) {
    final isUser = item.role == 'user';
    return PopupSurface(
      color: isUser
          ? const Color(0xFF263344)
          : FrostedGlassStyle.panelFillSolid,
      radius: 8,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  isUser ? 'You' : 'Agent',
                  style: TextStyle(
                    color: foregroundDim,
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (item.timestamp != null) ...[
                  const SizedBox(width: 8),
                  Text(
                    _formatCompactTimestamp(item.timestamp!),
                    style: TextStyle(
                      color: foregroundDim.withValues(alpha: 0.75),
                      fontSize: 10,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 4),
            Text(
              item.content,
              style: TextStyle(color: foreground, fontSize: 12, height: 1.4),
            ),
          ],
        ),
      ),
    );
  }
}

class _SessionPickerCard extends StatefulWidget {
  const _SessionPickerCard({
    required this.summary,
    required this.selected,
    required this.deleting,
    required this.foreground,
    required this.foregroundDim,
    required this.onSelect,
    required this.onDelete,
  });

  final AgentSessionSummary summary;
  final bool selected;
  final bool deleting;
  final Color foreground;
  final Color foregroundDim;
  final VoidCallback onSelect;
  final VoidCallback onDelete;

  @override
  State<_SessionPickerCard> createState() => _SessionPickerCardState();
}

class _SessionPickerCardState extends State<_SessionPickerCard> {
  var _hovered = false;

  @override
  Widget build(BuildContext context) {
    final session = widget.summary.session;
    final inUse = widget.summary.inUse;
    final fill = widget.selected
        ? const Color(0xFF263344)
        : _hovered
        ? const Color(0xFF303030)
        : FrostedGlassStyle.panelFillSolid;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.deleting ? null : widget.onSelect,
        child: PopupSurface(
          color: fill,
          radius: 10,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 9, 4, 9),
            child: Row(
              children: [
                Icon(
                  inUse ? Icons.visibility_outlined : Icons.forum_outlined,
                  size: 15,
                  color: inUse ? const Color(0xFF38BDF8) : widget.foreground,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              session.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: widget.foreground,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          if (inUse) ...[
                            const SizedBox(width: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(
                                  0xFF38BDF8,
                                ).withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(3),
                              ),
                              child: const Text(
                                'In use',
                                style: TextStyle(
                                  color: Color(0xFF38BDF8),
                                  fontSize: 9,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _formatFullTimestamp(session.updatedAt),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: widget.foregroundDim,
                          fontSize: 10,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                if (!inUse)
                  IconButton(
                    tooltip: 'Delete session',
                    onPressed: widget.deleting ? null : widget.onDelete,
                    icon: widget.deleting
                        ? SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: widget.foregroundDim,
                            ),
                          )
                        : Icon(
                            Icons.delete_outline,
                            size: 16,
                            color: widget.foregroundDim,
                          ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ── Logging helpers ─────────────────────────────────────────────────────────
//
// Single-line, structured `[agent] <event> key=val …` records.  Optimised
// for `flutter run` output where multi-line dumps wrapped onto subsequent
// lines and broke greppability — every meaningful event now fits on one
// line and follows the same shape so users can `grep '\[agent\] iter=2'`
// or `awk` over the stream.

/// Emit one structured `[agent] …` line.
void _logAgent(String event) {
  stdout.writeln('[agent] $event');
}

/// Emit one structured `[safety] …` line for dangerous-command events.
///
/// Kept separate from `_logAgent` so `[safety]` can be grepped on its
/// own — useful for post-mortems where the question is "did the agent
/// ever trip a safety rule?" without sifting through every iteration log.
void _logSafety(String event) {
  stdout.writeln('[safety] $event');
}

/// Quote and escape a string for safe inclusion in a single-line log
/// record.  Newlines become `\n`, tabs `\t`, and the result is truncated
/// at 120 chars with an ellipsis so a 64 KB blob doesn't blow up the
/// terminal scrollback.  Always returns a double-quoted token.
String _logQuote(String s) {
  const cap = 120;
  var v = s
      .replaceAll('\\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n')
      .replaceAll('\r', r'\r')
      .replaceAll('\t', r'\t');
  if (v.length > cap) v = '${v.substring(0, cap)}…';
  return '"$v"';
}

/// 4 px wide / tall transparent grab strip the user drags to resize the
/// AI panel.  Twin of `_ResizeHandle` in `ssh_session_view.dart` — kept
/// local so the AI panel library doesn't reach into the SFTP layer for
/// a private widget.
class _AiResizeHandle extends StatelessWidget {
  const _AiResizeHandle({required this.axis, required this.onDrag});

  final Axis axis;
  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: axis == Axis.horizontal
          ? SystemMouseCursors.resizeColumn
          : SystemMouseCursors.resizeRow,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanUpdate: (d) =>
            onDrag(axis == Axis.horizontal ? d.delta.dx : d.delta.dy),
        child: Container(
          width: axis == Axis.horizontal ? 4 : double.infinity,
          height: axis == Axis.vertical ? 4 : double.infinity,
          color: Colors.transparent,
        ),
      ),
    );
  }
}
