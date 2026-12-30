import 'agent_context_budget.dart';
import 'agent_output_store.dart';
import 'agent_tool_contract.dart';
import 'conversation_compactor.dart';

enum AgentCompactionOutcome { skipped, pruned, summarized, trimmed, obsolete }

/// Optional callback used during stage-1 pruning to offload large historical
/// tool outputs losslessly into [AgentOutputStore] before replacing them with
/// head/tail previews.
typedef AgentOutputArchiver =
    Future<AgentOutputReference?> Function(String output);

/// Owns tiered compaction decisions and transcript replacement without UI state:
/// - Stage 1 (zero-LLM rule-based pruning): offloads large old tool outputs
///   (≥2 KB) to [AgentOutputStore], replaces them with head/tail previews +
///   artifact ID, strips stale thinking/images/oversized write payloads from
///   older turns.
/// - Stage 2 (single tool-free LLM summary): runs when stage 1 does not free
///   enough budget, producing a 5-section structured summary; falls back
///   seamlessly to static truncation if summarization fails.
class AgentConversationManager {
  const AgentConversationManager();

  static const int _offloadThresholdChars = 2048;
  static const int _previewHeadChars = 500;
  static const int _previewTailChars = 500;
  static const int _writeArgPruneThresholdChars = 2048;
  static const String _compactedMarker = '[compacted_tool_output';
  static final RegExp _existingArtifactRe = RegExp(
    r'\[output_artifact\s+id=(out-[a-f0-9]+)\b',
  );

  Future<AgentCompactionOutcome> compactIfNeeded({
    required AgentConversationHistory history,
    required AgentContextBudget budget,
    required int? lastPromptTokenCount,
    required Future<String?> Function(String prompt) summarize,
    required bool Function() isCurrent,
    AgentOutputArchiver? saveOutput,
    List<String> planSteps = const [],
    String? taskNotesMarkdown,
    bool force = false,
    void Function()? onStart,
  }) async {
    final estimatedTokens = AgentContextBudget.estimateHistoryTokens(history);
    if (!force &&
        !budget.shouldCompact(
          estimatedTokens: estimatedTokens,
          exactUsageTokens: lastPromptTokenCount,
          itemCount: history.length,
        )) {
      return AgentCompactionOutcome.skipped;
    }

    // Stage 1: zero-cost deterministic pruning + lossless output offloading.
    final pruned = await _pruneHistoryInPlace(
      history: history,
      saveOutput: saveOutput,
    );
    if (!isCurrent()) return AgentCompactionOutcome.obsolete;
    if (pruned) {
      final afterPruneTokens = AgentContextBudget.estimateHistoryTokens(
        history,
      );
      final targetTokens = force
          ? (budget.hardLimitTokens * 0.75).floor()
          : budget.autoCompactAtTokens;
      if (afterPruneTokens < targetTokens) {
        return AgentCompactionOutcome.pruned;
      }
    }

    const pinnedItems = 2;
    const fallbackItems = 80;
    final fallbackTokenTarget = (budget.hardLimitTokens * 0.75).floor();
    final recentTokenBudget = (budget.contextWindowTokens * 0.2).round().clamp(
      2048,
      8000,
    );
    final candidate = history.compactionCandidate(
      pinnedItemCount: pinnedItems,
      recentItemCount: 16,
      recentTokenBudget: recentTokenBudget,
    );
    if (candidate.isEmpty) {
      if (!isCurrent()) return AgentCompactionOutcome.obsolete;
      history.trimToMaxItems(
        maxItems: fallbackItems,
        pinnedItemCount: pinnedItems,
      );
      history.trimToTokenBudget(
        maxTokens: fallbackTokenTarget,
        pinnedItemCount: pinnedItems,
      );
      return AgentCompactionOutcome.trimmed;
    }
    onStart?.call();
    final summary = await summarize(
      ConversationCompactor.buildPrompt(
        existingSummary: history.summaryContent ?? '',
        items: candidate,
        planSteps: planSteps,
        taskNotesMarkdown: taskNotesMarkdown,
      ),
    );
    if (!isCurrent()) return AgentCompactionOutcome.obsolete;
    if (summary != null) {
      history.replaceWithSummary(
        summary: summary,
        pinnedItemCount: pinnedItems,
        recentItemCount: 16,
        recentTokenBudget: recentTokenBudget,
      );
      return AgentCompactionOutcome.summarized;
    }
    history.trimToMaxItems(
      maxItems: fallbackItems,
      pinnedItemCount: pinnedItems,
    );
    history.trimToTokenBudget(
      maxTokens: fallbackTokenTarget,
      pinnedItemCount: pinnedItems,
    );
    return AgentCompactionOutcome.trimmed;
  }

  /// Stage-1 rule-based pruning. Mutates older items in [history] while
  /// leaving the most recent turn intact and preserving tool call/result
  /// pairing and provider wire invariants.
  Future<bool> _pruneHistoryInPlace({
    required AgentConversationHistory history,
    AgentOutputArchiver? saveOutput,
  }) async {
    if (history.length <= 2) return false;
    // Keep the trailing pair (latest assistant tool_calls + tool_results, or
    // the latest 2 items) untouched so active reasoning has full detail.
    var pruneEnd = history.length - 2;
    if (pruneEnd > 0 &&
        history[pruneEnd].toolResults.isNotEmpty &&
        history[pruneEnd - 1].toolCalls.isNotEmpty) {
      pruneEnd--;
    }
    if (pruneEnd <= 0) return false;

    // Last user-message index marks where the active user task starts; any
    // assistant tool-call turn before it belongs to an older completed task
    // whose thinking blocks / reasoning_content are no longer required by
    // DeepSeek or Anthropic continuation validation.
    var lastUserTextIndex = -1;
    for (var i = history.length - 1; i >= 0; i--) {
      if (history[i].role == 'user') {
        lastUserTextIndex = i;
        break;
      }
    }

    var changed = false;
    for (var i = 0; i < pruneEnd; i++) {
      final item = history[i];

      if (item.toolResults.isNotEmpty) {
        var itemChanged = false;
        final nextResults = <AgentToolResult>[];
        for (final result in item.toolResults) {
          var nextContent = result.content;
          var nextImages = result.images;
          if (nextImages.isNotEmpty) {
            nextImages = const [];
            nextContent =
                '$nextContent\n[prior image omitted during compaction]'.trim();
            itemChanged = true;
          }
          if (nextContent.length >= _offloadThresholdChars &&
              !nextContent.contains(_compactedMarker)) {
            final compacted = await _compactToolResultContent(
              nextContent,
              saveOutput: saveOutput,
            );
            if (compacted != null && compacted.length + 400 < nextContent.length) {
              nextContent = compacted;
              itemChanged = true;
            }
          }
          nextResults.add(
            itemChanged
                ? AgentToolResult(
                    toolCallId: result.toolCallId,
                    content: nextContent,
                    isError: result.isError,
                    images: nextImages,
                  )
                : result,
          );
        }
        if (itemChanged) {
          history[i] = AgentConversationItem.toolResults(nextResults);
          changed = true;
        }
        continue;
      }

      if (item.toolCalls.isNotEmpty) {
        var itemChanged = false;
        var nextReasoning = item.reasoningContent;
        var nextThinking = item.thinkingBlocks;
        if (i < lastUserTextIndex &&
            (nextReasoning != null && nextReasoning.isNotEmpty ||
                nextThinking.isNotEmpty)) {
          nextReasoning = null;
          nextThinking = const [];
          itemChanged = true;
        }
        final nextCalls = <AgentToolCall>[];
        for (final call in item.toolCalls) {
          final prunedCall = _pruneOversizedWriteCall(call);
          if (!identical(prunedCall, call)) {
            itemChanged = true;
          }
          nextCalls.add(prunedCall);
        }
        if (itemChanged) {
          history[i] = AgentConversationItem.assistantToolCalls(
            nextCalls,
            content: item.content,
            reasoningContent: nextReasoning,
            thinkingBlocks: nextThinking,
          );
          changed = true;
        }
        continue;
      }

      if (item.role != null && item.images.isNotEmpty) {
        history[i] = AgentConversationItem.text(
          role: item.role!,
          content:
              '${item.content ?? ''}\n[prior image omitted during compaction]'
                  .trim(),
        );
        changed = true;
      }
    }
    return changed;
  }

  Future<String?> _compactToolResultContent(
    String content, {
    AgentOutputArchiver? saveOutput,
  }) async {
    String? artifactId = _existingArtifactRe.firstMatch(content)?.group(1);
    if (artifactId == null && saveOutput != null) {
      try {
        final ref = await saveOutput(content);
        artifactId = ref?.id;
      } catch (_) {
        artifactId = null;
      }
    }
    final head = content.substring(0, _previewHeadChars);
    final tail = content.substring(content.length - _previewTailChars);
    final elided = content.length - _previewHeadChars - _previewTailChars;
    final refLine = artifactId == null
        ? '$_compactedMarker original_chars=${content.length}]'
        : '$_compactedMarker id=$artifactId original_chars=${content.length}; '
              'use read_output or grep_output with id="$artifactId" to inspect full output]';
    return '$refLine\n$head\n... [$elided chars elided] ...\n$tail';
  }

  static AgentToolCall _pruneOversizedWriteCall(AgentToolCall call) {
    if (call.name != 'write_file') return call;
    final rawContent = call.arguments['content'];
    if (rawContent is! String || rawContent.length < _writeArgPruneThresholdChars) {
      return call;
    }
    final path = call.arguments['path']?.toString() ?? '(unknown)';
    final stub = '[omitted ${rawContent.length} chars written to $path]';
    final prunedArgs = <String, Object?>{
      ...call.arguments,
      'content': stub,
    };
    return AgentToolCall.fromRaw(
          id: call.id,
          name: call.name,
          providerName: call.providerName,
          thoughtSignature: call.thoughtSignature,
          providerArguments: prunedArgs,
          arguments: prunedArgs,
        ) ??
        call;
  }
}
