import '../models/agent_config.dart';
import 'agent_stream_client_session.dart';
import 'agent_tool_contract.dart';
import 'llm_service.dart';

/// Model transport used by the runner. It has no dependency on a chat widget.
abstract interface class AgentModel {
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages);
  Future<String?> summarize(String prompt);
  void reset();
  void close();
}

/// Keeps one HTTP pool across model turns, including approval pauses.
class LlmAgentModel implements AgentModel {
  LlmAgentModel(
    this.config, {
    AgentStreamClientSession? session,
    String? conversationId,
    this.planEnabled,
    this.notesEnabled,
    this.exploreEnabled,
    this.reasoningLevel,
  }) : _session =
           session ?? AgentStreamClientSession(conversationId: conversationId);

  final AgentConfig config;

  /// Evaluated per request so a run can start advertising `update_plan` once
  /// it proves multi-step.
  final bool Function()? planEnabled;

  /// Whether `update_notes` working memory tool is offered.
  final bool Function()? notesEnabled;

  /// Whether the read-only `explore` subagent tool is offered.
  final bool Function()? exploreEnabled;

  /// Optional per-request reasoning effort override (for example, escalated
  /// to [AgentReasoningLevel.high] when semantic stall detection triggers).
  final AgentReasoningLevel? Function()? reasoningLevel;

  final AgentStreamClientSession _session;
  void Function()? _cancel;

  @override
  Stream<LlmStreamEvent> stream(List<AgentConversationItem> messages) async* {
    final plan = planEnabled?.call();
    final notes = notesEnabled?.call();
    final explore = exploreEnabled?.call();
    final reasoning = reasoningLevel?.call();
    final request = LlmService.chatStream(
      config: config,
      messages: messages,
      session: _session,
      profile:
          plan == null && notes == null && explore == null && reasoning == null
          ? null
          : AgentRequestProfile(
              planEnabled: plan ?? false,
              notesEnabled: notes ?? false,
              exploreEnabled: explore ?? false,
              reasoningLevel: reasoning,
            ),
    );
    _cancel = request.cancel;
    try {
      yield* request.stream;
    } finally {
      if (identical(_cancel, request.cancel)) _cancel = null;
    }
  }

  @override
  Future<String?> summarize(String prompt) =>
      LlmService.compactConversation(config: config, prompt: prompt);

  @override
  void reset() => _session.reset();

  @override
  void close() {
    _cancel?.call();
    _cancel = null;
    _session.close(force: true);
  }
}
