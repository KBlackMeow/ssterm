import 'dart:collection';
import 'dart:convert';

import 'conversation_compactor.dart';
import 'agent_image_attachment.dart';

/// Provider-neutral description of one parameter accepted by an agent tool.
class AgentToolParameter {
  final String type;
  final String? description;
  final bool required;
  final Object? defaultValue;
  final Map<String, Object>? items;
  final List<String>? enumValues;

  const AgentToolParameter._({
    required this.type,
    required this.required,
    this.description,
    this.defaultValue,
    this.items,
    this.enumValues,
  });

  const AgentToolParameter.string({
    bool required = false,
    String? description,
    String? defaultValue,
  }) : this._(
         type: 'string',
         required: required,
         description: description,
         defaultValue: defaultValue,
       );

  const AgentToolParameter.stringEnum({
    bool required = false,
    String? description,
    required List<String> values,
    String? defaultValue,
  }) : this._(
         type: 'string',
         required: required,
         description: description,
         enumValues: values,
         defaultValue: defaultValue,
       );

  const AgentToolParameter.boolean({
    bool required = false,
    String? description,
    bool? defaultValue,
  }) : this._(
         type: 'boolean',
         required: required,
         description: description,
         defaultValue: defaultValue,
       );

  const AgentToolParameter.integer({
    bool required = false,
    String? description,
    int? defaultValue,
  }) : this._(
         type: 'integer',
         required: required,
         description: description,
         defaultValue: defaultValue,
       );

  const AgentToolParameter.object({
    bool required = false,
    String? description,
    Map<String, Object?>? defaultValue,
  }) : this._(
         type: 'object',
         required: required,
         description: description,
         defaultValue: defaultValue,
       );

  const AgentToolParameter.array({
    bool required = false,
    String? description,
    required Map<String, Object> items,
    List<Object?>? defaultValue,
  }) : this._(
         type: 'array',
         required: required,
         description: description,
         items: items,
         defaultValue: defaultValue,
       );

  Map<String, Object> toJsonSchema() => {
    'type': type,
    'description': ?description,
    'items': ?items,
    'enum': ?enumValues,
  };
}

/// Provider-neutral description of a tool exposed to the model.
class AgentToolDefinition {
  final String name;
  final String description;
  final Map<String, AgentToolParameter> parameters;
  final Map<String, Object?>? inputSchema;
  final bool strict;

  const AgentToolDefinition({
    required this.name,
    required this.description,
    this.parameters = const {},
    this.inputSchema,
    this.strict = true,
  });

  /// Whether this tool's schema satisfies OpenAI's function-calling `strict`
  /// mode without rewriting optional parameters into nullable union types.
  ///
  /// OpenAI strict mode requires `additionalProperties: false` AND every
  /// declared property to appear in `required`. Built-in tools that expose
  /// optional parameters therefore emit `strict: false` so every OpenAI and
  /// OpenAI-compatible gateway accepts the schema uniformly.
  bool get isOpenAiStrictCompatible {
    if (!strict || inputSchema != null) return false;
    return parameters.values.every((param) => param.required);
  }

  /// Normalizes raw model-supplied arguments against this tool's schema:
  /// - drops explicit `null` values for optional parameters,
  /// - coerces safe JSON wire mismatches (e.g. `1.0` -> `1`, `"0"` -> `0`,
  ///   `"true"` -> `true`) for declared scalar types,
  /// - injects schema-declared [AgentToolParameter.defaultValue] defaults.
  Map<String, Object?> normalizeArguments(Map<String, Object?> raw) {
    final schema = toJsonSchema();
    final properties = schema['properties'] is Map
        ? (schema['properties'] as Map)
        : const <Object?, Object?>{};
    final requiredKeys = <String>{
      if (schema['required'] is List)
        for (final key in schema['required'] as List)
          if (key is String) key,
    };

    final normalized = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      final param = parameters[key];
      final propSchema = properties[key];
      final isRequired = param?.required ?? requiredKeys.contains(key);

      if (value == null) {
        final allowsNull =
            propSchema is Map && _schemaAllowsNull(propSchema['type']);
        if (!isRequired && !allowsNull) {
          continue;
        }
        normalized[key] = null;
        continue;
      }

      final expectedType =
          param?.type ?? (propSchema is Map ? propSchema['type'] : null);
      normalized[key] = _coerceScalar(value, expectedType);
    }

    for (final entry in parameters.entries) {
      final defaultValue = entry.value.defaultValue;
      if (defaultValue != null && !normalized.containsKey(entry.key)) {
        normalized[entry.key] = defaultValue;
      }
    }

    return Map<String, Object?>.unmodifiable(normalized);
  }

  static bool _schemaAllowsNull(Object? type) {
    if (type == 'null') return true;
    if (type is List) return type.contains('null');
    return false;
  }

  static Object? _coerceScalar(Object? value, Object? expectedType) {
    final target = switch (expectedType) {
      String t => t,
      List list =>
        list.whereType<String>().firstWhere(
          (t) => t != 'null',
          orElse: () => '',
        ),
      _ => '',
    };
    switch (target) {
      case 'integer':
        if (value is int) return value;
        if (value is double &&
            value.isFinite &&
            value == value.truncateToDouble()) {
          return value.toInt();
        }
        if (value is String) {
          final parsed = int.tryParse(value.trim());
          if (parsed != null) return parsed;
        }
        return value;
      case 'number':
        if (value is num) return value;
        if (value is String) {
          final parsed = num.tryParse(value.trim());
          if (parsed != null) return parsed;
        }
        return value;
      case 'boolean':
        if (value is bool) return value;
        if (value is String) {
          final lower = value.trim().toLowerCase();
          if (lower == 'true') return true;
          if (lower == 'false') return false;
        }
        return value;
      default:
        return value;
    }
  }

  Map<String, Object?> toJsonSchema() {
    final discoveredSchema = inputSchema;
    if (discoveredSchema != null) {
      return Map.unmodifiable(discoveredSchema);
    }
    final properties = <String, Object>{
      for (final entry in parameters.entries)
        entry.key: entry.value.toJsonSchema(),
    };
    final required = parameters.entries
        .where((entry) => entry.value.required)
        .map((entry) => entry.key)
        .toList(growable: false);
    return <String, Object>{
      'type': 'object',
      'properties': properties,
      if (required.isNotEmpty) 'required': required,
      'additionalProperties': false,
    };
  }
}

/// A normalized native tool invocation returned by any provider.
class AgentToolCall {
  final String id;
  final String name;

  /// Original provider-visible function name.  MCP calls are normalized to
  /// the executor's `mcp` bridge name, while this preserves the concrete
  /// function name needed in the following provider-native tool result turn.
  final String? providerName;

  /// Opaque Gemini reasoning state attached to a returned function call.
  /// It must be replayed unchanged with that call in later requests.
  final String? thoughtSignature;

  /// Original provider-visible arguments.  MCP execution uses a canonical
  /// bridge argument shape, while provider continuations must replay the
  /// arguments accepted by the concrete function schema.
  final Map<String, Object?>? providerArguments;
  final Map<String, Object?> arguments;

  const AgentToolCall._({
    required this.id,
    required this.name,
    this.providerName,
    this.thoughtSignature,
    this.providerArguments,
    required this.arguments,
  });

  /// Returns a copy with normalized runtime [arguments] while preserving the
  /// original [providerArguments] for exact provider transcript replay.
  AgentToolCall withNormalizedArguments(Map<String, Object?> normalized) =>
      AgentToolCall._(
        id: id,
        name: name,
        providerName: providerName,
        thoughtSignature: thoughtSignature,
        providerArguments: providerArguments ?? arguments,
        arguments: Map<String, Object?>.unmodifiable(normalized),
      );

  /// Returns null when [arguments] cannot be decoded to a JSON object.
  static AgentToolCall? fromRaw({
    required String id,
    required String name,
    String? providerName,
    String? thoughtSignature,
    Map<String, Object?>? providerArguments,
    required Object? arguments,
  }) {
    if (id.trim().isEmpty || name.trim().isEmpty) return null;
    final parsed = _argumentsObject(arguments);
    if (parsed == null) return null;
    return AgentToolCall._(
      id: id,
      name: name,
      providerName: providerName,
      thoughtSignature: thoughtSignature,
      providerArguments: providerArguments == null
          ? null
          : Map.unmodifiable(providerArguments),
      arguments: Map.unmodifiable(parsed),
    );
  }

  /// Legacy transcript representation used while panel history is text-only.
  Map<String, dynamic> toLegacyJson() => {
    'id': id,
    'name': name,
    'arguments': arguments,
  };

  static Map<String, Object?>? _argumentsObject(Object? raw) {
    if (raw is Map) {
      return raw.map((key, value) => MapEntry(key.toString(), value));
    }
    if (raw is! String) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    } on FormatException {
      return null;
    }
  }
}

/// One native tool outcome, correlated to its original provider call id.
class AgentToolResult {
  final String toolCallId;
  final String content;
  final bool isError;
  final List<AgentImageAttachment> images;

  const AgentToolResult({
    required this.toolCallId,
    required this.content,
    this.isError = false,
    this.images = const [],
  });
}

/// Opaque reasoning state that Anthropic-compatible providers require when
/// continuing an assistant turn which issued tools.
class AgentThinkingBlock {
  final String thinking;
  final String signature;

  const AgentThinkingBlock({required this.thinking, required this.signature});

  Map<String, String> toAnthropicJson() => {
    'type': 'thinking',
    'thinking': thinking,
    'signature': signature,
  };
}

/// Provider-neutral item retained in the agent conversation transcript.
///
/// Text remains role-based while tool calls and results stay structured until
/// a provider adapter serializes them for its native wire protocol.
class AgentConversationItem {
  final String? role;
  final String? content;

  /// Opaque model reasoning required by a provider when replaying an
  /// assistant tool-call turn. DeepSeek thinking-mode tool calls reject the
  /// continuation unless their original `reasoning_content` is included.
  final String? reasoningContent;
  final List<AgentThinkingBlock> thinkingBlocks;
  final List<AgentImageAttachment> images;
  final List<AgentToolCall> toolCalls;
  final List<AgentToolResult> toolResults;

  /// Optional creation timestamp for UI display and session snapshot
  /// persistence. Never serialized to provider wire payloads.
  final DateTime? timestamp;

  const AgentConversationItem._({
    this.role,
    this.content,
    this.reasoningContent,
    this.thinkingBlocks = const [],
    this.images = const [],
    this.toolCalls = const [],
    this.toolResults = const [],
    this.timestamp,
  });

  const AgentConversationItem.text({
    required String role,
    required String content,
    List<AgentImageAttachment> images = const [],
    DateTime? timestamp,
  }) : this._(
         role: role,
         content: content,
         images: images,
         timestamp: timestamp,
       );

  AgentConversationItem.assistantToolCalls(
    Iterable<AgentToolCall> calls, {
    String? content,
    String? reasoningContent,
    List<AgentThinkingBlock> thinkingBlocks = const [],
    DateTime? timestamp,
  }) : this._(
         content: content,
         reasoningContent: reasoningContent,
         thinkingBlocks: List.unmodifiable(thinkingBlocks),
         toolCalls: List.unmodifiable(calls),
         timestamp: timestamp,
       );

  AgentConversationItem.toolResults(Iterable<AgentToolResult> results)
    : this._(toolResults: List.unmodifiable(results));

  /// Conservative per-image token allowance so multimodal sessions trigger
  /// compaction before hitting provider context limits.
  static const int estimatedTokensPerImage = 1024;

  int estimatedTokens() {
    var bytes =
        utf8.encode(role ?? '').length + utf8.encode(content ?? '').length;
    var imageCount = images.length;
    for (final call in toolCalls) {
      bytes += utf8.encode(call.id).length;
      bytes += utf8.encode(call.name).length;
      bytes += utf8.encode(jsonEncode(call.arguments)).length;
    }
    for (final result in toolResults) {
      bytes += utf8.encode(result.toolCallId).length;
      bytes += utf8.encode(result.content).length;
      imageCount += result.images.length;
    }
    return (bytes / 3).ceil() + imageCount * estimatedTokensPerImage;
  }
}

/// Transitional list wrapper that keeps existing panel call sites source
/// compatible while storing only typed conversation items.
class AgentConversationHistory extends ListBase<AgentConversationItem> {
  final List<AgentConversationItem> _items = [];

  @override
  int get length => _items.length;

  @override
  set length(int value) => _items.length = value;

  @override
  AgentConversationItem operator [](int index) => _items[index];

  @override
  void operator []=(int index, AgentConversationItem value) {
    _items[index] = value;
  }

  @override
  void add(Object? element) {
    if (element is AgentConversationItem) {
      _items.add(element);
      return;
    }
    if (element is Map) {
      final role = element['role'];
      final content = element['content'];
      if (role is String && content is String) {
        // Host-managed tools (file approval, skill loading, or a user choice)
        // still report through this legacy text path. When it immediately
        // follows native calls, it must be encoded as tool results instead.
        final precedingCalls = _items.isEmpty
            ? const <AgentToolCall>[]
            : _items.last.toolCalls;
        if (role == 'user' && precedingCalls.isNotEmpty) {
          _items.add(
            AgentConversationItem.toolResults([
              for (final call in precedingCalls)
                AgentToolResult(toolCallId: call.id, content: content),
            ]),
          );
          return;
        }
        _items.add(AgentConversationItem.text(role: role, content: content));
        return;
      }
    }
    throw ArgumentError.value(element, 'element', 'Expected conversation item');
  }

  /// Retains the newest complete transcript groups without splitting native
  /// assistant tool calls from their following tool-result item.
  void trimToMaxItems({required int maxItems, int pinnedItemCount = 0}) {
    if (maxItems < 0 || pinnedItemCount < 0) {
      throw ArgumentError('maxItems and pinnedItemCount must be non-negative');
    }
    if (_items.length <= maxItems) return;
    var pinned = pinnedItemCount.clamp(0, _items.length);
    // The historical "first user + first assistant" pin can end on a
    // native assistant tool call. Its result is mandatory in the next
    // provider request, so include it in the pinned head as well.
    if (pinned > 0 &&
        pinned < _items.length &&
        _items[pinned - 1].toolCalls.isNotEmpty &&
        _items[pinned].toolResults.isNotEmpty) {
      pinned++;
    }
    final available = maxItems - pinned;
    if (available <= 0) {
      _items.removeRange(pinned, _items.length);
      return;
    }

    var start = _items.length;
    var kept = 0;
    while (start > pinned) {
      var groupStart = start - 1;
      var groupSize = 1;
      if (_items[groupStart].toolResults.isNotEmpty &&
          groupStart > pinned &&
          _items[groupStart - 1].toolCalls.isNotEmpty) {
        groupStart--;
        groupSize = 2;
      }
      if (kept + groupSize > available) break;
      kept += groupSize;
      start = groupStart;
    }
    if (start > pinned) _items.removeRange(pinned, start);
  }

  /// Drops oldest non-pinned transcript groups until total estimated tokens fit
  /// within [maxTokens], never splitting a tool_calls/tool_results pair and
  /// always retaining at least the newest group.
  void trimToTokenBudget({required int maxTokens, int pinnedItemCount = 0}) {
    if (maxTokens < 0 || pinnedItemCount < 0) {
      throw ArgumentError('maxTokens and pinnedItemCount must be non-negative');
    }
    var totalTokens = _items.fold<int>(
      0,
      (sum, item) => sum + item.estimatedTokens(),
    );
    if (totalTokens <= maxTokens) return;

    var pinned = pinnedItemCount.clamp(0, _items.length);
    if (pinned > 0 &&
        pinned < _items.length &&
        _items[pinned - 1].toolCalls.isNotEmpty &&
        _items[pinned].toolResults.isNotEmpty) {
      pinned++;
    }

    var pinnedTokens = 0;
    for (var i = 0; i < pinned; i++) {
      pinnedTokens += _items[i].estimatedTokens();
    }
    final budgetForTail = maxTokens - pinnedTokens;

    var start = _items.length;
    var keptTokens = 0;
    var keptGroups = 0;
    while (start > pinned) {
      var groupStart = start - 1;
      if (_items[groupStart].toolResults.isNotEmpty &&
          groupStart > pinned &&
          _items[groupStart - 1].toolCalls.isNotEmpty) {
        groupStart--;
      }
      var groupTokens = 0;
      for (var i = groupStart; i < start; i++) {
        groupTokens += _items[i].estimatedTokens();
      }
      if (keptGroups > 0 && keptTokens + groupTokens > budgetForTail) {
        break;
      }
      keptTokens += groupTokens;
      keptGroups++;
      start = groupStart;
    }
    if (start > pinned) _items.removeRange(pinned, start);
  }

  String? get summaryContent {
    for (var i = _items.length - 1; i >= 0; i--) {
      final summary = ConversationCompactor.unwrap(_items[i].content);
      if (summary != null) return summary;
    }
    return null;
  }

  bool needsCompaction({required int maxItems}) => _items.length > maxItems;

  List<AgentConversationItem> compactionCandidate({
    required int pinnedItemCount,
    required int recentItemCount,
    int? recentTokenBudget,
  }) {
    final start = _safeCompactionStart(pinnedItemCount);
    var end = _items.length;
    var kept = 0;
    var keptTokens = 0;
    while (end > start &&
        (recentTokenBudget == null
            ? kept < recentItemCount
            : keptTokens < recentTokenBudget || kept == 0)) {
      var groupStart = end - 1;
      var groupSize = 1;
      if (_items[groupStart].toolResults.isNotEmpty &&
          groupStart > start &&
          _items[groupStart - 1].toolCalls.isNotEmpty) {
        groupStart--;
        groupSize = 2;
      }
      if (recentTokenBudget == null && kept + groupSize > recentItemCount) {
        break;
      }
      final groupTokens = _items
          .sublist(groupStart, end)
          .fold<int>(0, (sum, item) => sum + item.estimatedTokens());
      if (recentTokenBudget != null &&
          kept > 0 &&
          keptTokens + groupTokens > recentTokenBudget) {
        break;
      }
      kept += groupSize;
      keptTokens += groupTokens;
      end = groupStart;
    }
    return List.unmodifiable(_items.sublist(start, end));
  }

  bool replaceWithSummary({
    required String summary,
    required int pinnedItemCount,
    required int recentItemCount,
    int? recentTokenBudget,
  }) {
    final candidate = compactionCandidate(
      pinnedItemCount: pinnedItemCount,
      recentItemCount: recentItemCount,
      recentTokenBudget: recentTokenBudget,
    );
    if (candidate.isEmpty) return false;
    final start = _safeCompactionStart(pinnedItemCount);
    final end = start + candidate.length;
    // Replace any existing summary directly preceding the candidate range so
    // repeated compactions never accumulate stale or duplicate summaries.
    var replaceStart = start;
    while (replaceStart > 0 &&
        ConversationCompactor.unwrap(_items[replaceStart - 1].content) !=
            null) {
      replaceStart--;
    }
    _items.replaceRange(replaceStart, end, [
      AgentConversationItem.text(
        role: 'user',
        content: ConversationCompactor.wrap(summary),
      ),
    ]);
    return true;
  }

  /// Returns the compaction start index, ensuring we never split a
  /// tool_calls/tool_results pair at the boundary between pinned items and
  /// the compaction candidate. If [pinnedItemCount] falls between an
  /// assistant tool_calls and its tool_results, the tool_calls is moved
  /// into the candidate so the pair stays together.
  int _safeCompactionStart(int pinnedItemCount) {
    final pinned = pinnedItemCount.clamp(0, _items.length);
    var start = pinned;
    while (start < _items.length &&
        ConversationCompactor.unwrap(_items[start].content) != null) {
      start++; // skip past any existing summary at the boundary
    }
    // Don't let the start boundary split a tool_calls/tool_results pair.
    if (start < _items.length &&
        start > 0 &&
        _items[start].toolResults.isNotEmpty &&
        _items[start - 1].toolCalls.isNotEmpty) {
      start--; // pull the tool_calls into the candidate
    }
    return start;
  }
}
