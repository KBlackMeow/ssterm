part of 'ai_assistant_panel.dart';

// ───────────────────────────────────────────────────────────────────────────
// _AiPanelContent — the stateless body of the AI panel (header,
// chat list, input bar, markdown rendering).
//
// Extracted from `ai_assistant_panel.dart` to keep that file under the
// project-wide 1000-line cap.  Stays a private widget because the only
// public surface of this library is [AiAssistantOverlay].
// ───────────────────────────────────────────────────────────────────────────

// ── Panel content ──────────────────────────────────────────────────────────

class _AiPanelContent extends StatelessWidget {
  const _AiPanelContent({
    required this.busy,
    required this.autoExecute,
    this.loopStatus,
    required this.messages,
    required this.textController,
    this.agentInputFocusNode,
    required this.scrollController,
    this.onTranscriptUserScroll,
    required this.onSend,
    required this.pendingImages,
    required this.onAddImage,
    required this.onRemoveImage,
    required this.onStop,
    required this.enabledSkills,
    required this.layoutRevision,
    this.queuedCount = 0,
    this.onAutoExecuteChanged,
    this.continuableNotice,
    this.onContinue,
    required this.markdownEnabled,
    this.terminalBackground,
    this.terminalLineHeight,
    this.onWriteProposalDecision,
    this.onEditProposalDecision,
    this.onDangerProposalDecision,
    this.onQuestionProposalDecision,
    this.onQuestionProposalOther,
    this.hasPendingQuestion = false,
    required this.position,
    required this.onClear,
    required this.onNewSession,
    required this.onContinueSession,
    this.onPositionToggle,
    this.flat = false,
  });

  final bool busy;
  final bool autoExecute;
  final String? loopStatus;
  final List<_ChatMessage> messages;
  final TextEditingController textController;

  /// Focus target for the agent-mode chat `TextField`.  Programmatically
  /// focused when the user taps "Other" on a pending question card —
  /// see `_AiAssistantOverlayState._beginCustomQuestionAnswer`.
  final FocusNode? agentInputFocusNode;
  final ScrollController scrollController;
  final VoidCallback? onTranscriptUserScroll;
  final VoidCallback onSend;
  final List<AgentImageAttachment> pendingImages;
  final VoidCallback onAddImage;
  final ValueChanged<AgentImageAttachment> onRemoveImage;

  /// Fires when the user taps the dedicated stop button (shown only while
  /// [busy] and not awaiting a question answer).  Distinct from [onSend],
  /// which always sends — queueing when the agent is engaged.
  final VoidCallback onStop;
  final List<Skill> enabledSkills;
  final ValueListenable<int> layoutRevision;

  /// Number of user messages waiting in the queue.  `> 0` shows a compact
  /// "queued" chip in the input bar so the user knows their earlier input
  /// hasn't been dropped while the agent is busy.
  final int queuedCount;
  final ValueChanged<bool>? onAutoExecuteChanged;

  /// The stop notice that offers a Continue button, if one currently does.
  final _ChatMessage? continuableNotice;
  final VoidCallback? onContinue;

  /// When `true`, AI replies are rendered with `gpt_markdown` (bold, lists,
  /// code blocks, …).  When `false`, they fall back to a plain `Text` —
  /// fastest, but ` ```bash ``` ` fences appear as literal characters.
  final bool markdownEnabled;

  /// Terminal pane's background color, propagated down so AI-reply code
  /// blocks visually agree with the terminal next to them.  See the
  /// `Theme(...)` wrap in `_buildAgentMessage` for why this matters.
  final Color? terminalBackground;

  /// User's configured terminal line-height, used for markdown code blocks.
  final double? terminalLineHeight;

  /// Handler the [_WriteProposalCard] calls when the user clicks Apply
  /// or Reject.  Wired to [_AiAssistantOverlayState._decideWriteProposal]
  /// in the state above — kept as a callback (instead of reaching into
  /// the state directly) so the panel content stays a pure stateless
  /// view, the same shape every other interactive control here uses.
  final void Function(
    _WriteProposal proposal, {
    required bool apply,
    String? reason,
  })?
  onWriteProposalDecision;

  /// Handler the [_EditProposalCard] calls when the user clicks Apply
  /// or Reject.  Same pattern as [onWriteProposalDecision] — the panel
  /// stays a pure view, the state machine lives in
  /// [_AiAssistantOverlayState._decideEditProposal].
  final void Function(
    _EditProposal proposal, {
    required bool apply,
    String? reason,
  })?
  onEditProposalDecision;

  /// Handler the [_DangerProposalCard] calls when the user clicks
  /// Approve or Reject.  Same pattern as [onWriteProposalDecision] —
  /// the panel stays a pure view, the state machine lives in
  /// [_AiAssistantOverlayState._decideDangerProposal].
  final void Function(
    _DangerProposal proposal, {
    required bool approve,
    String? reason,
  })?
  onDangerProposalDecision;

  /// Handler the [_QuestionProposalCard] calls when the user taps a
  /// regular option row (with that option's `label`).  Same pattern as
  /// [onDangerProposalDecision] — the state machine lives in
  /// [_AiAssistantOverlayState._decideQuestionProposal].
  final void Function(_QuestionProposal proposal, {required String answer})?
  onQuestionProposalDecision;

  /// Handler the [_QuestionProposalCard] calls when the user taps
  /// "Other" — does NOT resolve the proposal, just hands focus to the
  /// main input.  See [_AiAssistantOverlayState._beginCustomQuestionAnswer].
  final void Function(_QuestionProposal proposal)? onQuestionProposalOther;

  /// `true` while a [_QuestionProposal] is pending/awaiting a custom
  /// answer — i.e. `_pendingQuestionProposal != null` in the state above.
  ///
  /// The pause-in-place design deliberately keeps [busy] `true` for the
  /// entire time a question card is on screen (including while the user
  /// types a custom "Other" answer), so the loop stays suspended in place.
  /// But the dedicated stop button below must NOT render in that state:
  /// tapping Stop there would call [onStop], marking the question stale
  /// and discarding whatever the user just typed, directly contradicting
  /// the question card's own "send it" instruction. This flag lets the
  /// button distinguish "busy because waiting on the user" from "busy
  /// because the LLM/shell is actively working" without touching the
  /// meaning of [busy] itself.
  final bool hasPendingQuestion;

  /// Current dock side — drives the icon shown on the position toggle
  /// button so it reads "switch to the OTHER side".
  final AiPanelPosition position;

  /// Clears the current Agent conversation and all of its LLM context.
  final VoidCallback onClear;

  /// Creates an empty session and releases the previous session lease.
  final VoidCallback onNewSession;

  /// Opens the picker for an unlocked saved session.
  final VoidCallback onContinueSession;

  /// Tap handler for the position toggle in the mode-switch row.  Null
  /// hides the button (used in tests / hosts that don't persist
  /// layout).
  final VoidCallback? onPositionToggle;

  /// 嵌入桌面功能区时为 true：不画卡片描边和阴影。
  final bool flat;

  /// `true` when the input bar should show the red "Stop" button — i.e.
  /// genuinely busy AND not just paused on a pending question.  See
  /// [hasPendingQuestion] doc for why the two must be distinguished.  The
  /// send button itself always stays visible; the stop button is a separate
  /// control that appears only in this state.
  bool get showStopButton => busy && !hasPendingQuestion;

  @override
  Widget build(BuildContext context) {
    // Outer card fill: mirror the terminal pane's `chromeBackground` so the
    // floating card, the 8 px margin strip painted by [_AiAssistantOverlay],
    // and the Scaffold / tab-bar chrome around it all read as ONE contiguous
    // surface.  See the long-form rationale on `panelBg` in the overlay
    // build method: we deliberately avoid `AppColors.popup` here because it
    // derives from `chromeTabSelected` (the base chrome bg lifted ~16 %
    // toward white), which makes the card visibly lighter than the chrome
    // strip the user sees in the same screen region.  The card still reads
    // as a card because PopupSurface keeps its 1 px border + depth shadow.
    //
    // Interior accents (input bar fill, …) keep using `popupColor` so they
    // stay slightly lifted from the card body — that's the demarcation
    // between chat history and the input bar.
    final popupColor =
        AppColors.maybeOf(context)?.popup ?? FrostedGlassStyle.panelFillFrosted;
    final surfaceColor = terminalBackground ?? popupColor;

    return PopupSurface(
      flat: flat,
      color: surfaceColor,
      // Match SFTP's rounded, frosted-glass card look — same radius constant
      // as `_SftpFloatingChrome` so both panels read as siblings.
      radius: FrostedGlassStyle.panelRadius,
      // backdropBlur intentionally OFF here.
      //
      // The card's fill is now `terminalBackground` (= chromeBackground),
      // the SAME colour the Scaffold, the 8 px strip behind this card,
      // and the terminal pane above all paint with.  Three reasons to
      // keep blur disabled:
      //
      //   1. With wallpaper OFF, `chromeBackground` is fully opaque —
      //      BackdropFilter has nothing useful to blur (the source is
      //      a uniform colour) and just burns GPU on every frame.
      //
      //   2. With wallpaper ON, `chromeBackground` is alpha-blended on
      //      top of the wallpaper, but [WallpaperBackground] already
      //      runs an `ImageFiltered(blur: wallpaperBlur)` so the
      //      wallpaper hitting this layer is ALREADY blurred.  Adding
      //      a second 20 px BackdropFilter blur re-samples the
      //      already-blurred wallpaper and Skia on Metal produces
      //      visible banding / ripple patterns on the panel — the
      //      exact artefact the user reported.  Letting the wallpaper
      //      come through with its single, intentional blur keeps the
      //      panel area visually identical to the terminal area.
      //
      //   3. SFTP's PopupSurface still uses `backdropBlur: 20` because
      //      it intentionally floats on the popup tint (which is more
      //      transparent) and benefits from a visible glass effect.
      //      This card no longer needs that distinction since it
      //      shares the chrome colour outright.
      backdropBlur: 0,
      child: Column(
        children: [
          _AgentHeader(
            position: position,
            onClear: onClear,
            onNewSession: onNewSession,
            onContinueSession: onContinueSession,
            onPositionToggle: onPositionToggle,
          ),
          // Conversation area
          Expanded(
            child: messages.isEmpty
                ? _agentEmptyState(context)
                : NotificationListener<UserScrollNotification>(
                    onNotification: (notification) {
                      if (notification.direction != ScrollDirection.idle) {
                        onTranscriptUserScroll?.call();
                      }
                      return false;
                    },
                    child: SelectionArea(
                      child: ListView.builder(
                        controller: scrollController,
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        itemCount:
                            messages.length + (loopStatus != null ? 1 : 0),
                        itemBuilder: (ctx, i) {
                          if (loopStatus != null && i == messages.length) {
                            return _loopStatusIndicator(context, loopStatus!);
                          }
                          return _buildAgentMessage(ctx, messages[i]);
                        },
                      ),
                    ),
                  ),
          ),
          // Input bar — text field + auto-execute toggle + send/stop button.
          // 与聊天区同属一张卡片：不单独着色，也不画分隔线，视觉上是一个整体。
          Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (pendingImages.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Wrap(
                      spacing: 6,
                      children: [
                        for (final image in pendingImages)
                          InputChip(
                            avatar: CircleAvatar(
                              backgroundImage: MemoryImage(
                                base64Decode(image.base64Data),
                              ),
                            ),
                            label: Text(image.displayName),
                            onDeleted: () => onRemoveImage(image),
                          ),
                      ],
                    ),
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Container(
                        key: const ValueKey('agent-input-row'),
                        height: 34,
                        decoration: BoxDecoration(
                          color: Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: const Color(
                              0xFF2472C8,
                            ).withValues(alpha: 0.3),
                            width: 1,
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            GestureDetector(
                              onTap: onAddImage,
                              child: const Padding(
                                padding: EdgeInsets.only(left: 8, right: 2),
                                child: Icon(
                                  Icons.attach_file,
                                  size: 18,
                                  color: _kAccent,
                                ),
                              ),
                            ),
                            Expanded(
                              child: _SlashCommandTextField(
                                controller: textController,
                                focusNode: agentInputFocusNode,
                                skills: enabledSkills,
                                layoutRevision: layoutRevision,
                                panelSurface: terminalBackground,
                                onSubmitted: onSend,
                              ),
                            ),
                            // Compact auto-execute chip inside the input field row
                            Tooltip(
                              message: autoExecute
                                  ? '自动模式：仅危险命令需要确认'
                                  : '审慎模式：普通命令直接执行，警告和危险命令需要确认',
                              child: GestureDetector(
                                onTap: () =>
                                    onAutoExecuteChanged?.call(!autoExecute),
                                child: Container(
                                  height: 20,
                                  margin: const EdgeInsets.only(right: 4),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: autoExecute
                                        ? const Color(
                                            0xFF2E7D32,
                                          ).withValues(alpha: 0.3)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: autoExecute
                                          ? const Color(
                                              0xFF2E7D32,
                                            ).withValues(alpha: 0.5)
                                          : dimColor(
                                              context,
                                            ).withValues(alpha: 0.25),
                                      width: 1,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.auto_awesome,
                                        size: 10,
                                        color: autoExecute
                                            ? const Color(0xFF2EE767)
                                            : dimColor(context),
                                      ),
                                      const SizedBox(width: 3),
                                      Text(
                                        'Auto',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w600,
                                          color: autoExecute
                                              ? const Color(0xFF2E7D32)
                                              : dimColor(context),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            // Queued-input chip — how many typed messages are
                            // waiting for the current turn to finish.
                            if (queuedCount > 0)
                              Container(
                                height: 20,
                                margin: const EdgeInsets.only(right: 4),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(
                                    0xFF2472C8,
                                  ).withValues(alpha: 0.2),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.schedule,
                                      size: 10,
                                      color: Color(0xFF2472C8),
                                    ),
                                    const SizedBox(width: 3),
                                    Text(
                                      '$queuedCount',
                                      style: const TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF2472C8),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            // Dedicated stop button — only while genuinely busy.
                            // Cancels the current turn (and completes any dangling
                            // tool call) without discarding queued input.
                            if (showStopButton)
                              GestureDetector(
                                onTap: onStop,
                                child: Container(
                                  width: 26,
                                  height: 26,
                                  margin: const EdgeInsets.only(right: 4),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFF6E67),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: const Icon(
                                    Icons.stop_rounded,
                                    size: 13,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            // Send button — always available.  Sends now, or queues
                            // the message when the agent is engaged.
                            GestureDetector(
                              onTap: onSend,
                              child: Container(
                                width: 26,
                                height: 26,
                                margin: const EdgeInsets.only(right: 4),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: const Color(0xFF2472C8),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: const Icon(
                                  Icons.send_rounded,
                                  size: 13,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Color dimColor(BuildContext context) =>
      (AppColors.maybeOf(context)?.foregroundDim ?? _kFgInactive).withValues(
        alpha: 0.6,
      );

  Widget _loopStatusIndicator(BuildContext context, String status) {
    final dim = dimColor(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 1.5),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              status,
              style: TextStyle(
                color: dim,
                fontSize: 11,
                fontStyle: FontStyle.italic,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _agentEmptyState(BuildContext context) {
    final dim = (AppColors.maybeOf(context)?.foregroundDim ?? _kFgInactive)
        .withValues(alpha: 0.5);
    final dimmer = dim.withValues(alpha: 0.6);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.auto_awesome, size: 28, color: dim),
          const SizedBox(height: 12),
          Text(
            'What can the Agent\nhelp you with today?',
            textAlign: TextAlign.center,
            style: TextStyle(color: dim, fontSize: 13, height: 1.5),
          ),
          const SizedBox(height: 14),
          Text(
            'Tip: type /help to see slash-commands',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: dimmer,
              fontSize: 11,
              fontFamily: 'JetBrainsMono',
            ),
          ),
        ],
      ),
    );
  }

  /// Renders the AI reply with `gpt_markdown` inside a scoped `Theme`
  /// override so the package's hardcoded `CodeField` widget picks up:
  ///   • our 13 px font (instead of the Material `bodyMedium = 14 px` it
  ///     reads from `theme.textTheme.bodyMedium` via the `Material` widget
  ///     wrapper around the code block — see Flutter's `material.dart:476`,
  ///     which wraps the child in `AnimatedDefaultTextStyle(style:
  ///     widget.textStyle ?? Theme.of(context).textTheme.bodyMedium!)`,
  ///     stomping any outer `DefaultTextStyle.merge` we set.  The ONLY way
  ///     to influence it is to override `theme.textTheme.bodyMedium` itself.
  ///   • the active terminal pane's background color (instead of the
  ///     Material default `colorScheme.onInverseSurface`, which is a near-
  ///     white pill on a dark UI — visually disconnected from the dark
  ///     terminal sitting next to the chat panel).  CodeField reads the
  ///     bg from `Theme.of(context).colorScheme.onInverseSurface`, so we
  ///     swap that one slot in the colorScheme.
  Widget _buildMarkdown(BuildContext context, String text, Color fg) {
    final base = Theme.of(context);
    // Fall back to a neutral-dark surface when there's no active pane
    // (settings tab, transient state, …).  Slight transparency lets the
    // chat panel's own frosted bg bleed through, which softens the edge.
    final codeBg = terminalBackground ?? Colors.black.withValues(alpha: 0.35);

    // Keep code blocks at the terminal's density. Prose uses a separate
    // line-height to leave room for inline-code backgrounds and borders.
    final lh = terminalLineHeight ?? 1.2;

    final bodyMedium = (base.textTheme.bodyMedium ?? const TextStyle())
        .copyWith(
          fontSize: 13,
          fontFamily: _agentBodyFontFamily,
          fontFamilyFallback: _agentBodyFontFallback,
          fontWeight: FontWeight.w400,
          color: fg,
          height: lh,
        );
    // gpt_markdown maps `#`..`######` to Material headline/title styles
    // (32/28/24/22/16/14), which dwarf the 13px body. Pin them near body size.
    TextStyle heading(double size) => bodyMedium.copyWith(
      fontSize: size,
      fontWeight: FontWeight.w600,
      height: 1.4,
    );
    return Theme(
      data: base.copyWith(
        textTheme: base.textTheme.copyWith(
          bodyMedium: bodyMedium,
          headlineLarge: heading(18),
          headlineMedium: heading(16),
          headlineSmall: heading(15),
          titleLarge: heading(14),
          titleMedium: heading(13),
          titleSmall: heading(13),
        ),
        colorScheme: base.colorScheme.copyWith(onInverseSurface: codeBg),
      ),
      child: GptMarkdown(
        text,
        inlineCodeStyle: const InlineCodeStyle(
          padding: EdgeInsets.zero,
          borderWidth: 0,
        ),
        style: TextStyle(
          color: fg,
          fontSize: 13,
          height: 1.5,
          fontFamily: _agentBodyFontFamily,
          fontFamilyFallback: _agentBodyFontFallback,
          fontWeight: FontWeight.w400,
        ),
        // gpt_markdown replaces the body style for `#` headings with its
        // Material headline style. Match the body font and weight on Windows
        // so CJK glyphs do not switch face inside the same reply.
        styleSheet: Platform.isWindows
            ? GptMarkdownStyleSheet(
                heading: HeadingStyle(
                  textStyle: TextStyle(
                    fontFamily: _agentBodyFontFamily,
                    fontFamilyFallback: _agentBodyFontFallback,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              )
            : null,
        // We override fenced-code-block rendering for two reasons:
        //   1. `gpt_markdown` 1.1.7's `CodeBlockMd` regex captures the
        //      `\n` BEFORE the closing fence into the body string, then
        //      only strips the literal backticks — leaving a phantom
        //      blank line at the bottom of every code block.  We trim
        //      trailing whitespace ourselves to fix this.
        //   2. The default `CodeField` widget uses `EdgeInsets.all(16)`
        //      padding, which is too airy for short shell commands.  We
        //      use tighter padding so single-line commands like `ls -al`
        //      no longer look stranded inside a tall card.
        codeBuilder: (ctx, name, code, closed) => _AiCodeBlock(
          name: name,
          code: code,
          background: codeBg,
          foreground: fg,
          lineHeight: lh,
        ),
      ),
    );
  }

  Widget _buildAgentMessage(BuildContext context, _ChatMessage msg) {
    final fg = AppColors.maybeOf(context)?.foreground ?? _kFgActive;
    final dim = (AppColors.maybeOf(context)?.foregroundDim ?? _kFgInactive)
        .withValues(alpha: 0.6);
    final surface =
        AppColors.maybeOf(context)?.popup ?? const Color(0xAA1A1A1A);

    if (msg.isSystem) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: _CommandResultCard(
          command: msg.commandRun ?? '',
          output: msg.text,
          purpose: msg.commandPurpose,
          exitCode: msg.commandExitCode,
          lastThreeLines: msg.commandLastThreeLines ?? const [],
          running: msg.commandRunning == true,
          risk: msg.commandRisk,
        ),
      );
    }

    // File-write proposal: distinct Apply/Reject card with diff preview.
    // Owns its own surface to make it visually unmissable — a write is
    // an irreversible operation, so it must NOT look like a regular
    // notice / system result.
    //
    // If [onWriteProposalDecision] is null the card still renders, but
    // the buttons are no-ops — same defensive shape as the rest of the
    // panel callbacks (the host can always pass null when in a state
    // where decisions don't make sense, e.g. mid-tear-down).
    final proposal = msg.writeProposal;
    if (proposal != null) {
      final decide = onWriteProposalDecision;
      return Padding(
        padding: const EdgeInsets.only(bottom: 12, left: 32),
        child: _WriteProposalCard(
          proposal: proposal,
          onApply: decide == null ? () {} : () => decide(proposal, apply: true),
          onReject: decide == null
              ? ({String? reason}) {}
              : ({String? reason}) =>
                    decide(proposal, apply: false, reason: reason),
        ),
      );
    }

    // File-edit proposal: same Apply/Reject shell as the write-proposal
    // card, but the body renders a line-level diff instead of a flat
    // content preview — see `_EditProposalCard`.
    final editProposal = msg.editProposal;
    if (editProposal != null) {
      final decide = onEditProposalDecision;
      return Padding(
        padding: const EdgeInsets.only(bottom: 12, left: 32),
        child: _EditProposalCard(
          proposal: editProposal,
          onApply: decide == null
              ? () {}
              : () => decide(editProposal, apply: true),
          onReject: decide == null
              ? ({String? reason}) {}
              : ({String? reason}) =>
                    decide(editProposal, apply: false, reason: reason),
        ),
      );
    }

    // Dangerous-command proposal: same Apply/Reject pattern as the
    // file-write card, distinct visual hierarchy.  Card-level null
    // callback collapses to a no-op for the same defensive reason as
    // the write-proposal handler above.
    final danger = msg.dangerProposal;
    if (danger != null) {
      final decide = onDangerProposalDecision;
      return Padding(
        padding: const EdgeInsets.only(bottom: 12, left: 32),
        child: _DangerProposalCard(
          proposal: danger,
          onApprove: decide == null
              ? () {}
              : () => decide(danger, approve: true),
          onReject: decide == null
              ? ({String? reason}) {}
              : ({String? reason}) =>
                    decide(danger, approve: false, reason: reason),
        ),
      );
    }

    // Ask-user question: multiple-choice card, structured sibling of
    // the plain `[ASK_USER]` free-text prompt.  Same null-callback
    // no-op fallback as the two cards above.
    final question = msg.questionProposal;
    if (question != null) {
      final decide = onQuestionProposalDecision;
      final other = onQuestionProposalOther;
      return Padding(
        padding: const EdgeInsets.only(bottom: 12, left: 32),
        child: _QuestionProposalCard(
          proposal: question,
          onOptionSelected: decide == null
              ? (_) {}
              : (label) => decide(question, answer: label),
          onOther: other == null ? () {} : () => other(question),
        ),
      );
    }

    // MCP tool call result: expandable card showing tool name, server,
    // and content blocks.
    final mcpResult = msg.mcpResultData;
    if (mcpResult != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12, left: 32),
        child: _McpResultCard(data: mcpResult),
      );
    }

    final toolOutput = msg.toolOutputData;
    if (toolOutput != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: _ToolOutputCard(data: toolOutput),
      );
    }

    final toolCalls = msg.toolCallData;
    if (toolCalls != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: _ToolCallCard(data: toolCalls),
      );
    }

    // `== true` instead of plain truthy check — `isNotice` is `bool?` so
    // legacy hot-reloaded objects (where the field didn't exist when they
    // were constructed) safely compare to false instead of throwing on a
    // null getter result.  See `_ChatMessage.isNotice` doc for context.
    if (msg.isNotice == true) {
      // Subdued info card — distinct from AI replies so users immediately
      // recognise this as a client-side notice (slash-command output)
      // rather than thinking the AI answered them.
      final noticeFg = dim.withValues(alpha: 0.85);
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: surface.withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: dim.withValues(alpha: 0.15), width: 0.5),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline, size: 14, color: noticeFg),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildMarkdown(context, msg.text, noticeFg),
                    if (identical(msg, continuableNotice))
                      TextButton(
                        onPressed: onContinue,
                        child: const Text('Continue'),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (msg.isUser) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (msg.timestamp != null)
              _buildMessageTimestamp(msg.timestamp!, dim),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 24,
                  height: 24,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: const Color(0xFF2472C8).withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(
                    Icons.person_outline,
                    size: 14,
                    color: const Color(0xFF2472C8),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (msg.text.isNotEmpty)
                        Text(
                          msg.text,
                          style: TextStyle(
                            color: fg,
                            fontSize: 13,
                            height: 1.5,
                            fontFamily: _agentBodyFontFamily,
                            fontFamilyFallback: _agentBodyFontFallback,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      for (final image in msg.images)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Image.memory(
                                  base64Decode(image.base64Data),
                                  width: 180,
                                  height: 120,
                                  fit: BoxFit.cover,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                image.displayName,
                                style: TextStyle(color: fg, fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (msg.timestamp != null)
            _buildMessageTimestamp(msg.timestamp!, dim),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 24,
                height: 24,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _kAccent.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Icon(
                  Icons.auto_awesome,
                  size: 14,
                  color: _kAccent,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (msg.error != null)
                      // Explicit SelectableText + copy button: the bare Text relied
                      // on the transcript's SelectionArea, which is unreliable
                      // for this card (selection is dropped on list rebuilds and
                      // on touch platforms), leaving the error uncopyable.
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: SelectableText(
                              msg.error!,
                              style: const TextStyle(
                                color: Color(0xFFFF6E67),
                                fontSize: 13,
                                height: 1.5,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Copy',
                            visualDensity: VisualDensity.compact,
                            iconSize: 14,
                            constraints: const BoxConstraints(
                              minWidth: 28,
                              minHeight: 28,
                            ),
                            padding: EdgeInsets.zero,
                            color: const Color(0xFFFF6E67),
                            icon: const Icon(Icons.copy_rounded),
                            onPressed: () => Clipboard.setData(
                              ClipboardData(text: msg.error!),
                            ),
                          ),
                        ],
                      )
                    else ...[
                      if (msg.streaming &&
                          msg.reasoningTokenCount == null &&
                          msg.text.isEmpty)
                        const _WaitingDots(),
                      if (msg.reasoning != null)
                        _ReasoningSection(
                          reasoning: msg.reasoning!,
                          tokenCount: msg.reasoningTokenCount,
                          isExactTokenCount:
                              msg.hasExactReasoningTokenCount == true,
                        ),
                      if (markdownEnabled && msg.text.isNotEmpty)
                        _buildMarkdown(context, msg.text, fg)
                      else
                        Text(
                          msg.text,
                          style: TextStyle(color: fg, fontSize: 13, height: 1.5),
                        ),
                    ],
                    // Proposed commands no longer render here at all — every
                    // command (dangerous or not) now surfaces as its own
                    // `_DangerProposal` card (see ai_assistant_panel_loop.dart's
                    // per-command confirmation gate), inserted as a separate
                    // message right after this one.
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMessageTimestamp(DateTime timestamp, Color dim) {
    final compact = _formatCompactTimestamp(timestamp);
    final full = _formatFullTimestamp(timestamp);
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Tooltip(
          message: full,
          waitDuration: const Duration(milliseconds: 400),
          child: Text(
            compact,
            style: TextStyle(
              color: dim.withValues(alpha: 0.72),
              fontSize: 10,
              height: 1.2,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}

String _twoDigits(int n) => n.toString().padLeft(2, '0');

String _formatFullTimestamp(DateTime dt) {
  final local = dt.toLocal();
  return '${local.year.toString().padLeft(4, '0')}-'
      '${_twoDigits(local.month)}-${_twoDigits(local.day)} '
      '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}:'
      '${_twoDigits(local.second)}';
}

String _formatCompactTimestamp(DateTime dt, {DateTime? now}) {
  final local = dt.toLocal();
  final ref = (now ?? DateTime.now()).toLocal();
  final sameYear = local.year == ref.year;
  final sameDay =
      sameYear && local.month == ref.month && local.day == ref.day;
  if (sameDay) {
    return '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}:'
        '${_twoDigits(local.second)}';
  }
  if (sameYear) {
    return '${_twoDigits(local.month)}-${_twoDigits(local.day)} '
        '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}';
  }
  return '${local.year.toString().padLeft(4, '0')}-'
      '${_twoDigits(local.month)}-${_twoDigits(local.day)} '
      '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}';
}

/// Compact slash-command completion rendered directly above the input. It is
/// deliberately a regular widget rather than a modal menu: typing continues
/// to filter it and a selection leaves the command editable before sending.
class _SlashCommandMenu extends StatelessWidget {
  const _SlashCommandMenu({
    required this.query,
    required this.skills,
    required this.onSelected,
    this.panelSurface,
  });

  final String query;
  final List<Skill> skills;
  final ValueChanged<String> onSelected;
  final Color? panelSurface;

  static const _commands = <(String command, String description)>[
    ('/help', 'Show all commands'),
    ('/?', 'Show all commands'),
    ('/commands', 'Show available Agent actions'),
    ('/skills', 'Show enabled Skills'),
    ('/new', 'Start a new session'),
    ('/clear', 'Clear this chat'),
    ('/reset', 'Clear this chat'),
  ];

  @override
  Widget build(BuildContext context) {
    final matches = matchesFor(query, skills);
    if (matches.isEmpty) return const SizedBox.shrink();
    final fg = AppColors.maybeOf(context)?.foreground ?? _kFgActive;
    final dim = (AppColors.maybeOf(context)?.foregroundDim ?? _kFgInactive)
        .withValues(alpha: 0.75);
    final visibleRows = matches.length < 5 ? matches.length : 5;
    // Size the command column to the longest command (monospace ≈ 6.8 px per
    // char at 11 px) so long skill ids aren't clipped by a fixed width.
    final longest = matches.fold<int>(
      0,
      (m, item) => item.$1.length > m ? item.$1.length : m,
    );
    final commandWidth = (longest * 6.8 + 10).clamp(78.0, 260.0).toDouble();
    return PopupSurface(
      key: const ValueKey('slash-command-menu'),
      color: panelSurface ?? AppColors.maybeOf(context)?.popup,
      radius: FrostedGlassStyle.panelRadius,
      backdropBlur: 0,
      child: SizedBox(
        // Exactly five 25 px rows at most. Additional completions scroll,
        // never creating a partial sixth row.
        height: visibleRows * 25.0 + 6,
        child: ListView.builder(
          shrinkWrap: true,
          itemExtent: 25,
          padding: const EdgeInsets.symmetric(vertical: 3),
          itemCount: matches.length,
          itemBuilder: (context, index) {
            final item = matches[index];
            return InkWell(
              onTap: () => onSelected(item.$1),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: commandWidth,
                      child: Text(
                        item.$1,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: fg,
                          fontSize: 11,
                          fontFamily: 'JetBrainsMono',
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        item.$2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: dim, fontSize: 10),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  static List<(String command, String description)> matchesFor(
    String query,
    List<Skill> skills,
  ) => [
    ..._commands,
    for (final skill in skills) ('/${skill.id}', skill.description),
  ].where((item) => item.$1.startsWith(query)).toList(growable: false);

  static double heightFor(String query, List<Skill> skills) {
    final count = matchesFor(query, skills).length;
    return (count < 5 ? count : 5) * 25.0 + 6;
  }
}

/// Text input plus an overlay-backed slash completion list.  The follower is
/// outside the input column, so suggestions float over the transcript rather
/// than pushing it upward.
class _SlashCommandTextField extends StatefulWidget {
  const _SlashCommandTextField({
    required this.controller,
    required this.focusNode,
    required this.skills,
    required this.layoutRevision,
    this.panelSurface,
    required this.onSubmitted,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final List<Skill> skills;
  final ValueListenable<int> layoutRevision;
  final Color? panelSurface;
  final VoidCallback onSubmitted;

  @override
  State<_SlashCommandTextField> createState() => _SlashCommandTextFieldState();
}

class _SlashCommandTextFieldState extends State<_SlashCommandTextField> {
  OverlayEntry? _overlay;
  double _inputWidth = 260;
  Offset _inputOrigin = Offset.zero;
  bool _suppressOverlay = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncOverlay);
    widget.layoutRevision.addListener(_scheduleOverlayReposition);
  }

  @override
  void didUpdateWidget(covariant _SlashCommandTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncOverlay);
      widget.controller.addListener(_syncOverlay);
    }
    if (oldWidget.layoutRevision != widget.layoutRevision) {
      oldWidget.layoutRevision.removeListener(_scheduleOverlayReposition);
      widget.layoutRevision.addListener(_scheduleOverlayReposition);
    }
    if (oldWidget.controller != widget.controller) _syncOverlay();
  }

  void _scheduleOverlayReposition() {
    if (_overlay == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _overlay == null) return;
      _captureInputGeometry();
      _overlay!.markNeedsBuild();
    });
  }

  void _syncOverlay() {
    if (_suppressOverlay) {
      _removeOverlay();
      return;
    }
    final query = widget.controller.text.trimLeft().toLowerCase();
    if (!query.startsWith('/')) {
      _removeOverlay();
      return;
    }
    if (_SlashCommandMenu.matchesFor(query, widget.skills).isEmpty) {
      _removeOverlay();
      return;
    }
    if (_overlay == null) {
      _captureInputGeometry();
      _overlay = OverlayEntry(builder: _buildOverlay);
      Overlay.of(context, rootOverlay: true).insert(_overlay!);
    } else {
      _overlay!.markNeedsBuild();
    }
  }

  /// Overlay entries use full-screen constraints. Cache the input row's
  /// position and width before creating the entry, then position the menu
  /// explicitly instead of allowing a follower to expand vertically.
  void _captureInputGeometry() {
    final target = context.findRenderObject();
    if (target is! RenderBox || !target.hasSize) return;
    _inputWidth = target.size.width;
    _inputOrigin = target.localToGlobal(Offset.zero);

    // The first wider Flex ancestor is the input row. Align to that row,
    // rather than only to the editable text area, so the popup follows the
    // Agent panel's input geometry including its attachment and action space.
    RenderObject? ancestor = target.parent;
    while (ancestor != null) {
      if (ancestor is RenderFlex &&
          ancestor.hasSize &&
          ancestor.size.width > target.size.width) {
        final rowOrigin = ancestor.localToGlobal(Offset.zero);
        _inputWidth = ancestor.size.width;
        _inputOrigin = rowOrigin;
        return;
      }
      ancestor = ancestor.parent;
    }
  }

  Widget _buildOverlay(BuildContext context) {
    final query = widget.controller.text.trimLeft().toLowerCase();
    final height = _SlashCommandMenu.heightFor(query, widget.skills);
    return Positioned(
      left: _inputOrigin.dx,
      top: _inputOrigin.dy - height - 6,
      width: _inputWidth,
      height: height,
      child: Material(
        color: Colors.transparent,
        child: _SlashCommandMenu(
          query: query,
          skills: widget.skills,
          panelSurface: widget.panelSurface,
          onSelected: _selectCommand,
        ),
      ),
    );
  }

  void _selectCommand(String command) {
    // TextEditingController notifies synchronously for both text and
    // selection writes. Suppress those notifications while the overlay is
    // dismissed so a matching completed command cannot recreate it.
    _suppressOverlay = true;
    widget.controller.value = TextEditingValue(
      text: command,
      selection: TextSelection.collapsed(offset: command.length),
    );
    _removeOverlay();
    widget.focusNode?.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _suppressOverlay = false;
    });
  }

  void _removeOverlay() {
    _overlay?.remove();
    _overlay = null;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncOverlay);
    widget.layoutRevision.removeListener(_scheduleOverlayReposition);
    _removeOverlay();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
    controller: widget.controller,
    focusNode: widget.focusNode,
    textInputAction: TextInputAction.send,
    style: TextStyle(
      color: AppColors.maybeOf(context)?.foreground ?? _kFgActive,
      fontSize: 13,
      height: 1.2,
      fontFamily: _agentBodyFontFamily,
      fontFamilyFallback: _agentBodyFontFallback,
      fontWeight: FontWeight.w400,
    ),
    decoration: InputDecoration(
      hintText: 'Ask AI anything…  (/help)',
      hintStyle: TextStyle(
        color: const Color(0xFF8E8E8E),
        fontSize: 13,
        fontFamily: _agentBodyFontFamily,
        fontFamilyFallback: _agentBodyFontFallback,
        fontWeight: FontWeight.w400,
      ),
      border: InputBorder.none,
      contentPadding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
      isDense: true,
    ),
    onSubmitted: (_) => widget.onSubmitted(),
  );
}

class _ToolCallCard extends StatelessWidget {
  final _ToolCallData data;
  const _ToolCallCard({required this.data});

  @override
  Widget build(BuildContext context) {
    final fg =
        AppColors.maybeOf(context)?.foreground ?? const Color(0xFFD4D4D4);
    final dim =
        (AppColors.maybeOf(context)?.foregroundDim ?? const Color(0xFF8E8E8E))
            .withValues(alpha: 0.7);
    final surface =
        AppColors.maybeOf(context)?.popup ?? const Color(0xAA1A1A1A);

    return Material(
      color: surface.withValues(alpha: 0.4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: Colors.blue.withValues(alpha: 0.22)),
      ),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        dense: true,
        leading: Icon(
          Icons.handyman_outlined,
          size: 16,
          color: Colors.blue.shade300,
        ),
        title: Text(
          data.summary,
          textAlign: TextAlign.left,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: fg,
          ),
        ),
        children: [
          for (final call in data.calls)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    call.name,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'id: ${call.id}',
                    style: TextStyle(
                      fontSize: 10,
                      color: dim,
                      fontFamily: 'monospace',
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    data.formattedArgumentsFor(call),
                    style: TextStyle(
                      fontSize: 11,
                      color: fg,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Simple card rendering an MCP tool call result.
class _McpResultCard extends StatefulWidget {
  final _McpResultData data;
  const _McpResultCard({required this.data});

  @override
  State<_McpResultCard> createState() => _McpResultCardState();
}

class _McpResultCardState extends State<_McpResultCard> {
  static const _kCollapsedLines = 4;

  var _expanded = false;
  // The whole card starts as a one-line header; the body is opt-in.
  var _cardExpanded = false;

  @override
  Widget build(BuildContext context) {
    final fg =
        AppColors.maybeOf(context)?.foreground ?? const Color(0xFFD4D4D4);
    final dim =
        (AppColors.maybeOf(context)?.foregroundDim ?? const Color(0xFF8E8E8E))
            .withValues(alpha: 0.6);
    final surface =
        AppColors.maybeOf(context)?.popup ?? const Color(0xAA1A1A1A);

    final result = widget.data.result;
    final isError = result.isError;
    final lines = _contentLines(result.content);
    final overflow = !_expanded && lines.length > _kCollapsedLines;
    final preview = overflow
        ? lines.sublist(0, _kCollapsedLines).join('\n')
        : lines.join('\n');

    return Container(
      decoration: BoxDecoration(
        color: surface.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isError
              ? Colors.red.withValues(alpha: 0.3)
              : Colors.green.withValues(alpha: 0.15),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _CollapsibleHeader(
            expanded: _cardExpanded,
            onToggle: () => setState(() => _cardExpanded = !_cardExpanded),
            dim: dim,
            leading: [
              Icon(
                isError ? Icons.error_outline : Icons.handyman_outlined,
                size: 14,
                color: isError ? Colors.red.shade300 : Colors.green.shade300,
              ),
            ],
            title: 'MCP: ${widget.data.serverId}/${widget.data.toolName}',
            titleStyle: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
          if (_cardExpanded && lines.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 8),
                  if (_expanded)
                    for (final block in result.content)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: _buildContentBlock(block, dim, fg),
                      )
                  else
                    Text(
                      preview,
                      style: TextStyle(
                        fontSize: 12,
                        color: fg,
                        fontFamily: 'monospace',
                      ),
                    ),
                  if (overflow) ...[
                    const SizedBox(height: 4),
                    GestureDetector(
                      onTap: () => setState(() => _expanded = true),
                      child: Text(
                        '+ ${lines.length - _kCollapsedLines} more lines',
                        style: TextStyle(
                          color: dim,
                          fontSize: 11,
                          fontStyle: FontStyle.italic,
                          decoration: TextDecoration.underline,
                          decorationColor: dim.withValues(alpha: 0.4),
                        ),
                      ),
                    ),
                  ],
                  if (_expanded && lines.length > _kCollapsedLines) ...[
                    const SizedBox(height: 4),
                    GestureDetector(
                      onTap: () => setState(() => _expanded = false),
                      child: Text(
                        'Collapse',
                        style: TextStyle(
                          color: dim,
                          fontSize: 11,
                          fontStyle: FontStyle.italic,
                          decoration: TextDecoration.underline,
                          decorationColor: dim.withValues(alpha: 0.4),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  List<String> _contentLines(Iterable<McpContentBlock> blocks) {
    final lines = <String>[];
    for (final block in blocks) {
      if (block.type == 'text') {
        lines.addAll((block.text ?? '').split('\n'));
      } else {
        lines.add(_contentLabel(block));
      }
    }
    return lines;
  }

  String _contentLabel(McpContentBlock block) {
    switch (block.type) {
      case 'image':
        return '[image: ${block.mimeType ?? "unknown"}]';
      case 'resource':
        return '[resource: ${block.uri ?? "unknown"}]';
      default:
        return '[${block.type} content]';
    }
  }

  Widget _buildContentBlock(McpContentBlock block, Color dim, Color fg) {
    switch (block.type) {
      case 'text':
        return Text(
          block.text ?? '',
          style: TextStyle(fontSize: 12, color: fg, fontFamily: 'monospace'),
        );
      case 'image':
        return Text(
          _contentLabel(block),
          style: TextStyle(
            fontSize: 11,
            color: dim,
            fontStyle: FontStyle.italic,
          ),
        );
      case 'resource':
        return Text(
          _contentLabel(block),
          style: TextStyle(
            fontSize: 11,
            color: dim,
            fontStyle: FontStyle.italic,
          ),
        );
      default:
        return Text(
          _contentLabel(block),
          style: TextStyle(
            fontSize: 11,
            color: dim,
            fontStyle: FontStyle.italic,
          ),
        );
    }
  }
}
