part of 'llm_service.dart';

// ───────────────────────────────────────────────────────────────────────────
// Provider-specific HTTP and streaming implementations.
//
// Extracted from `llm_service.dart` to keep that file under the project-wide
// 1000-line cap.  They are top-level private functions (instead of statics
// on [LlmService]) because Dart classes can't be split across files and
// these helpers have no instance state — they only differ by HTTP wire
// shape (OpenAI-compatible vs Anthropic vs Google Gemini).
// ───────────────────────────────────────────────────────────────────────────

HttpClient _createTimeoutHttpClient() {
  final client = HttpClient();
  try {
    client.connectionTimeout = LlmService.httpConnectionTimeout;
    client.idleTimeout = LlmService.streamChunkTimeout;
  } on UnimplementedError {
    // Ignore on minimal test HttpClient doubles injected via HttpOverrides.
  }
  return client;
}

LlmStreamEvent? _usageDiagnostics(ProviderTokenUsage usage) {
  if (usage.isEmpty) return null;
  return LlmStreamEvent.diagnostics(
    malformedEventCount: 0,
    reasoningTokenCount: usage.reasoningTokenCount,
    promptTokenCount: usage.promptTokenCount,
    completionTokenCount: usage.completionTokenCount,
  );
}

// ── OpenAI-compatible (OpenAI, DeepSeek, etc.) ──────────────────────────

/// Whether OpenAI-compatible requests to [provider]/[model] should replay
/// sanitized `reasoning_content` on assistant tool-call turns.
bool _shouldIncludeOpenAiReasoning(ProviderConfig provider, String model) {
  if (provider.id == 'deepseek' ||
      provider.id == 'glm' ||
      provider.id == 'kimi' ||
      provider.id == 'qwen') {
    return true;
  }
  final lower = model.toLowerCase();
  return lower.contains('deepseek') ||
      lower.contains('kimi') ||
      lower.contains('glm-') ||
      lower.contains('qwen3') ||
      lower.contains('qwq');
}

/// Whether [provider]/[model] strictly requires `reasoning_content` to be
/// present (at least as `""`) on every assistant tool-call message while
/// thinking mode is active.
bool _requiresOpenAiReasoningField(
  ProviderConfig provider,
  String model,
  AgentReasoningLevel? reasoningLevel,
) {
  if (reasoningLevel == AgentReasoningLevel.disabled) return false;
  if (provider.id == 'deepseek') return true;
  final lower = model.toLowerCase();
  return lower.contains('deepseek-reasoner') ||
      lower.contains('deepseek-r1') ||
      lower.contains('deepseek-v3.2') ||
      lower.contains('deepseek-v4');
}

bool _openAiSupportsReasoningEffort(ProviderConfig provider, String model) {
  if (provider.id != 'chatgpt') return false;
  final lower = model.toLowerCase();
  return RegExp(r'^(?:o[134]\b|o[134]-|gpt-5)').hasMatch(lower);
}

Future<LlmResponse> _callOpenAiCompatible(
  ProviderConfig provider,
  String model,
  String apiKey,
  List<AgentConversationItem> messages,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  AgentReasoningLevel? reasoningLevel,
  bool jsonMode = false,
}) async {
  final baseUrl = provider.baseUrl ?? 'https://api.openai.com/v1';
  final url = baseUrl.endsWith('/chat/completions')
      ? baseUrl
      : '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/chat/completions';

  final client = _createTimeoutHttpClient();
  try {
    Future<({int status, String body})> send(bool withJsonMode) async {
      final body = {
        'model': model,
        'messages': [
          {'role': 'system', 'content': systemPrompt},
          ...AgentProviderTools.openAiMessages(
            messages,
            includeReasoningContent: _shouldIncludeOpenAiReasoning(
              provider,
              model,
            ),
            requireReasoningContent: _requiresOpenAiReasoningField(
              provider,
              model,
              reasoningLevel,
            ),
          ),
        ],
        'max_tokens': maxOutputTokens ?? provider.maxOutputTokensFor(model),
        if (tools.isNotEmpty) 'tools': AgentProviderTools.openAiTools(tools),
        if (tools.isNotEmpty) 'tool_choice': 'auto',
        if (withJsonMode) 'response_format': const {'type': 'json_object'},
        if (provider.id == 'deepseek' && reasoningLevel != null)
          'thinking': {
            'type': reasoningLevel == AgentReasoningLevel.disabled
                ? 'disabled'
                : 'enabled',
          },
        if ((provider.id == 'deepseek' ||
                _openAiSupportsReasoningEffort(provider, model)) &&
            reasoningLevel != null &&
            reasoningLevel != AgentReasoningLevel.disabled)
          'reasoning_effort': reasoningLevel.name,
      };
      final request = await client.postUrl(Uri.parse(url));
      _applyGatewayHeaders(request, client, url);
      request.headers.set('Content-Type', 'application/json; charset=utf-8');
      request.headers.set('Authorization', 'Bearer $apiKey');
      request.add(utf8.encode(jsonEncode(body)));
      final response = await request.close();
      final responseBody = await response.transform(utf8.decoder).join();
      return (status: response.statusCode, body: responseBody);
    }

    var result = await send(jsonMode);
    // A strict gateway may reject the optional response_format parameter.
    // Degrade to prompt-only JSON once so such endpoints keep working.
    if (result.status == 400 && jsonMode) {
      result = await send(false);
    }
    if (result.status != 200) {
      return LlmResponse(
        text: '',
        error: 'HTTP ${result.status}: ${_extractError(result.body)}',
      );
    }

    final data = jsonDecode(result.body) as Map<String, dynamic>;
    final choice =
        (data['choices'] as List?)?.firstOrNull as Map<String, dynamic>?;
    final text = choice?['message']?['content'] as String? ?? '';
    return LlmResponse(
      text: text,
      toolCalls: AgentProviderTools.parseOpenAiToolCalls(data),
      usage: ProviderTokenUsage.fromOpenAi(data),
    );
  } finally {
    client.close(force: true);
  }
}

// ── Anthropic Claude ───────────────────────────────────────────────────

/// Wrap our system prompt in Anthropic's content-block list form with a
/// single `cache_control: {type: ephemeral}` breakpoint at the end.
///
/// Why this matters: the system prompt is ~3–4 KB (≈ 1 K tokens), it's
/// stable across a session, and EVERY agent loop iteration replays it.
/// With the breakpoint, Anthropic caches the prefix for 5 minutes and
/// subsequent calls within that window get a ~90% price discount on
/// the cached input tokens AND lower TTFT.  Without it, no caching.
///
/// Notes / constraints from
/// https://docs.anthropic.com/en/docs/build-with-claude/prompt-caching:
///   • Minimum cacheable prefix: 1024 tokens (Sonnet/Opus).  Our prompt
///     is borderline — caches if the active model supports it, falls
///     through silently when below threshold.  Either way, no error.
///   • Cache key includes model, system, tools, and any earlier cached
///     prefix.  Toggling a skill DOES change the key (different prompt)
///     — that's fine; we just pay one cache-write the next turn.
///   • At most 4 breakpoints per request.  We use 1.  Future work could
///     add a second on the long-form skill body once it's loaded — that
///     would cache the skill across follow-up turns within the session.
///   • Anthropic ignores `cache_control` on requests below the size
///     threshold; safe to always include.
List<Map<String, dynamic>> _anthropicSystemBlock(String prompt) => [
  {
    'type': 'text',
    'text': prompt,
    'cache_control': {'type': 'ephemeral'},
  },
];

Future<LlmResponse> _callAnthropic(
  ProviderConfig provider,
  String model,
  String apiKey,
  List<AgentConversationItem> messages,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  AgentReasoningLevel? reasoningLevel,
  bool jsonMode = false,
}) async {
  final baseUrl = provider.baseUrl ?? 'https://api.anthropic.com';
  final url = '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/v1/messages';

  final apiMessages = _applyAnthropicHistoryCacheBreakpoints(
    AgentProviderTools.anthropicMessages(messages),
  );
  // Anthropic has no response_format parameter; the native JSON technique is
  // an assistant prefill that the model must continue into an object.
  if (jsonMode) {
    apiMessages.add({'role': 'assistant', 'content': '{'});
  }

  final body = {
    'model': model,
    'system': _anthropicSystemBlock(systemPrompt),
    'messages': apiMessages,
    'max_tokens': maxOutputTokens ?? provider.maxOutputTokensFor(model),
    if (tools.isNotEmpty)
      'tools': _applyAnthropicToolCacheBreakpoint(
        AgentProviderTools.anthropicTools(tools),
      ),
    if (tools.isNotEmpty) 'tool_choice': {'type': 'auto'},
  };
  final thinkingBudget = switch (reasoningLevel) {
    AgentReasoningLevel.low => 512,
    AgentReasoningLevel.medium => 1024,
    _ => 2048,
  };
  // Extended thinking is incompatible with assistant prefill, so JSON mode
  // deliberately wins over thinking for these bounded structured calls.
  if (!jsonMode &&
      _anthropicSupportsThinking(model) &&
      reasoningLevel != null &&
      reasoningLevel != AgentReasoningLevel.disabled &&
      (maxOutputTokens == null || maxOutputTokens > thinkingBudget)) {
    body['thinking'] = {'type': 'enabled', 'budget_tokens': thinkingBudget};
  }

  final client = _createTimeoutHttpClient();
  try {
    final request = await client.postUrl(Uri.parse(url));
    _applyGatewayHeaders(request, client, url);
    request.headers.set('Content-Type', 'application/json; charset=utf-8');
    request.headers.set('x-api-key', apiKey);
    request.headers.set('anthropic-version', '2023-06-01');
    request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    final responseBody = await response.transform(utf8.decoder).join();

    if (response.statusCode != 200) {
      return LlmResponse(
        text: '',
        error: 'HTTP ${response.statusCode}: ${_extractError(responseBody)}',
      );
    }

    final data = jsonDecode(responseBody) as Map<String, dynamic>;
    final content = data['content'] as List?;
    if (content == null || content.isEmpty) {
      return LlmResponse(text: '');
    }
    final text = content
        .where((c) => c['type'] == 'text')
        .map((c) => c['text'] as String)
        .join('\n');
    return LlmResponse(
      // The prefill is not echoed back, so re-attach it to form the object.
      text: jsonMode ? '{$text' : text,
      toolCalls: AgentProviderTools.parseAnthropicToolCalls(data),
      usage: ProviderTokenUsage.fromAnthropic(data),
    );
  } finally {
    client.close(force: true);
  }
}

// ── Google Gemini ──────────────────────────────────────────────────────

Future<LlmResponse> _callGemini(
  ProviderConfig provider,
  String model,
  String apiKey,
  List<AgentConversationItem> messages,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  bool jsonMode = false,
}) async {
  final baseUrl =
      provider.baseUrl ?? 'https://generativelanguage.googleapis.com/v1beta';
  final url =
      '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/models/$model:generateContent';

  final contents = AgentProviderTools.geminiContents(messages);

  final body = {
    'system_instruction': {
      'parts': [
        {'text': systemPrompt},
      ],
    },
    'contents': contents,
    'generationConfig': {
      'maxOutputTokens': maxOutputTokens ?? provider.maxOutputTokensFor(model),
      // Gemini's native JSON mode: constrains output to valid JSON.
      if (jsonMode) 'responseMimeType': 'application/json',
    },
    if (tools.isNotEmpty) 'tools': AgentProviderTools.geminiTools(tools),
  };

  final client = _createTimeoutHttpClient();
  try {
    final request = await client.postUrl(Uri.parse(url));
    _applyGatewayHeaders(request, client, url);
    request.headers.set('Content-Type', 'application/json; charset=utf-8');
    request.headers.set('x-goog-api-key', apiKey);
    request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    final responseBody = await response.transform(utf8.decoder).join();

    if (response.statusCode != 200) {
      return LlmResponse(
        text: '',
        error: 'HTTP ${response.statusCode}: ${_extractError(responseBody)}',
      );
    }

    final data = jsonDecode(responseBody) as Map<String, dynamic>;
    final candidates = data['candidates'] as List?;
    final parts = candidates?.firstOrNull?['content']?['parts'] as List?;
    final text =
        parts
            ?.where((p) => p['text'] != null)
            .map((p) => p['text'] as String)
            .join('\n') ??
        '';
    return LlmResponse(
      text: text,
      toolCalls: AgentProviderTools.parseGeminiToolCalls(data),
      usage: ProviderTokenUsage.fromGemini(data),
    );
  } finally {
    client.close(force: true);
  }
}

// ── Shared utilities ───────────────────────────────────────────────────

String _extractError(String responseBody) {
  try {
    final data = jsonDecode(responseBody) as Map<String, dynamic>;
    return data['error']?['message'] as String? ??
        data['error']?.toString() ??
        responseBody;
  } catch (_) {
    return responseBody.length > 200
        ? responseBody.substring(0, 200)
        : responseBody;
  }
}

Duration? _parseRetryAfter(HttpHeaders headers) {
  final raw = headers.value(HttpHeaders.retryAfterHeader)?.trim();
  if (raw == null || raw.isEmpty) return null;
  final seconds = int.tryParse(raw);
  if (seconds != null && seconds > 0) {
    return Duration(seconds: seconds);
  }
  try {
    final when = HttpDate.parse(raw);
    final diff = when.difference(DateTime.now().toUtc());
    return diff > Duration.zero ? diff : null;
  } catch (_) {
    return null;
  }
}

/// Marks the final Anthropic tool schema with an ephemeral cache breakpoint so
/// stable tool definitions are cached alongside the system prompt.
List<Map<String, Object?>> _applyAnthropicToolCacheBreakpoint(
  List<Map<String, Object?>> tools,
) {
  if (tools.isEmpty) return tools;
  return [
    ...tools.take(tools.length - 1),
    {
      ...tools.last,
      'cache_control': const {'type': 'ephemeral'},
    },
  ];
}

/// Adds up to two ephemeral cache breakpoints on recent user-turn boundaries in
/// Anthropic conversation history (keeping total breakpoints <= 4 with system
/// and tools).
List<Map<String, Object?>> _applyAnthropicHistoryCacheBreakpoints(
  List<Map<String, Object?>> messages,
) {
  if (messages.isEmpty) return messages;
  final userIndices = <int>[
    for (var i = 0; i < messages.length; i++)
      if (messages[i]['role'] == 'user') i,
  ];
  if (userIndices.isEmpty) return messages;
  final targets = <int>{userIndices.last};
  if (userIndices.length >= 3) {
    targets.add(userIndices[userIndices.length - 2]);
  }
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < messages.length; i++) {
    final msg = messages[i];
    if (!targets.contains(i)) {
      out.add(msg);
      continue;
    }
    final content = msg['content'];
    if (content is String) {
      out.add({
        ...msg,
        'content': [
          {
            'type': 'text',
            'text': content,
            'cache_control': const {'type': 'ephemeral'},
          },
        ],
      });
    } else if (content is List && content.isNotEmpty) {
      final blocks = content
          .map((b) => b is Map ? Map<String, Object?>.from(b) : b)
          .toList();
      final last = blocks.last;
      if (last is Map<String, Object?>) {
        last['cache_control'] = const {'type': 'ephemeral'};
      }
      out.add({...msg, 'content': blocks});
    } else {
      out.add(msg);
    }
  }
  return out;
}

// ── Streaming providers ────────────────────────────────────────────────
//
// Each stream yields LlmStreamEvent('reasoning' | 'text', chunk).
// The HttpClient instance is owned by [LlmService.chatStream] so callers
// can cancel an in-flight stream by closing the client (which aborts the
// underlying request).  Hence these functions take the client as an
// argument and never close it themselves.

// ── OpenAI / DeepSeek streaming ──────────────────────────────────────

class _OpenAiStreamingToolCall {
  String? id;
  String? name;
  final arguments = StringBuffer();
}

/// Stateful decoder for the `data:` payloads in an OpenAI-compatible SSE
/// stream. Public so its provider-wire behavior can be regression-tested
/// without making real network or keychain calls.
class OpenAiStreamAccumulator {
  final Map<int, _OpenAiStreamingToolCall> _toolCalls = {};

  String? finishReason;
  int malformedEventCount = 0;
  int? reasoningTokenCount;
  int? promptTokenCount;
  int? completionTokenCount;

  List<LlmStreamEvent> addData(String data) {
    try {
      final decoded = jsonDecode(data);
      if (decoded is! Map<String, dynamic>) {
        malformedEventCount++;
        return const [];
      }
      final usage = decoded['usage'];
      if (usage is Map) {
        final tokenUsage = ProviderTokenUsage.fromOpenAi(usage);
        promptTokenCount ??= tokenUsage.promptTokenCount;
        completionTokenCount ??= tokenUsage.completionTokenCount;
        reasoningTokenCount ??= tokenUsage.reasoningTokenCount;
      }
      final choices = decoded['choices'];
      if (choices is! List || choices.isEmpty) return const [];
      final rawChoice = choices.first;
      if (rawChoice is! Map) {
        malformedEventCount++;
        return const [];
      }
      final choice = rawChoice.cast<String, dynamic>();
      final rawFinishReason = choice['finish_reason'];
      if (rawFinishReason is String && rawFinishReason.isNotEmpty) {
        finishReason = rawFinishReason;
      }

      final rawDelta = choice['delta'];
      if (rawDelta == null) return const [];
      if (rawDelta is! Map) {
        malformedEventCount++;
        return const [];
      }
      final delta = rawDelta.cast<String, dynamic>();
      final rawToolCalls = delta['tool_calls'];
      if (rawToolCalls is List) {
        for (final raw in rawToolCalls) {
          if (raw is! Map) {
            malformedEventCount++;
            continue;
          }
          final index = raw['index'];
          if (index is! int) {
            malformedEventCount++;
            continue;
          }
          final pending = _toolCalls.putIfAbsent(
            index,
            _OpenAiStreamingToolCall.new,
          );
          final id = raw['id'];
          if (id is String && id.isNotEmpty) pending.id = id;
          final function = raw['function'];
          if (function is Map) {
            final name = function['name'];
            if (name is String && name.isNotEmpty) pending.name = name;
            final fragment = function['arguments'];
            if (fragment is String) pending.arguments.write(fragment);
          }
        }
      }

      final events = <LlmStreamEvent>[];
      final reasoning = delta['reasoning_content'];
      if (reasoning is String && reasoning.isNotEmpty) {
        events.add(LlmStreamEvent('reasoning', reasoning));
      }
      final content = delta['content'];
      if (content is String && content.isNotEmpty) {
        events.add(LlmStreamEvent('text', content));
      }
      return events;
    } on FormatException {
      malformedEventCount++;
      return const [];
    } on TypeError {
      malformedEventCount++;
      return const [];
    }
  }

  List<LlmStreamEvent> finish() {
    final events = <LlmStreamEvent>[];
    for (final entry in _toolCalls.entries) {
      final pending = entry.value;
      final call = AgentToolCall.fromRaw(
        id: pending.id ?? 'call_openai_stream_${entry.key}',
        name: pending.name ?? '',
        arguments: pending.arguments.toString(),
      );
      if (call == null) {
        malformedEventCount++;
      } else {
        events.add(LlmStreamEvent('tool_call', '', toolCall: call));
      }
    }
    return events;
  }
}

Stream<LlmStreamEvent> _streamOpenAi(
  ProviderConfig provider,
  String model,
  String apiKey,
  List<AgentConversationItem> messages,
  HttpClient client,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  AgentReasoningLevel? reasoningLevel,
  bool jsonMode = false,
}) async* {
  final baseUrl = provider.baseUrl ?? 'https://api.openai.com/v1';
  final url = baseUrl.endsWith('/chat/completions')
      ? baseUrl
      : '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/chat/completions';

  final isDeepSeek = provider.id == 'deepseek';

  Future<HttpClientResponse> send(bool withJsonMode) async {
    final body = <String, dynamic>{
      'model': model,
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        ...AgentProviderTools.openAiMessages(
          messages,
          includeReasoningContent: _shouldIncludeOpenAiReasoning(
            provider,
            model,
          ),
          requireReasoningContent: _requiresOpenAiReasoningField(
            provider,
            model,
            reasoningLevel,
          ),
        ),
      ],
      'max_tokens': maxOutputTokens ?? provider.maxOutputTokensFor(model),
      'stream': true,
      // Chat Completions sends stream usage only when explicitly requested.
      // Limit this extension to our known OpenAI-compatible providers so custom
      // endpoints are not rejected for an unsupported optional parameter.
      if (provider.id == 'chatgpt' || isDeepSeek)
        'stream_options': {'include_usage': true},
      if (tools.isNotEmpty) 'tools': AgentProviderTools.openAiTools(tools),
      if (tools.isNotEmpty) 'tool_choice': 'auto',
      // GLM's OpenAI-compatible stream omits function-call deltas unless this
      // vendor extension is enabled (GLM-4.6 and newer).
      if (provider.id == 'glm' && tools.isNotEmpty) 'tool_stream': true,
      // GLM clears prior reasoning by default. Preserve it between tool turns
      // so the model can continue its interleaved-thinking chain.
      if (provider.id == 'glm')
        'thinking': {'type': 'enabled', 'clear_thinking': false},
      // DeepSeek thinking-mode tool calls require the model's original
      // `reasoning_content` in the following assistant turn. The transcript
      // adapter above preserves that opaque state, and this toggles the mode.
      if (isDeepSeek)
        'thinking': {
          'type': reasoningLevel == AgentReasoningLevel.disabled
              ? 'disabled'
              : 'enabled',
        },
      if ((isDeepSeek || _openAiSupportsReasoningEffort(provider, model)) &&
          reasoningLevel != AgentReasoningLevel.disabled)
        'reasoning_effort': (reasoningLevel ?? AgentReasoningLevel.high).name,
      if (withJsonMode) 'response_format': const {'type': 'json_object'},
    };
    final request = await client.postUrl(Uri.parse(url));
    _applyGatewayHeaders(request, client, url);
    request.headers.set('Content-Type', 'application/json; charset=utf-8');
    request.headers.set('Authorization', 'Bearer $apiKey');
    request.add(utf8.encode(jsonEncode(body)));
    return request.close();
  }

  var response = await send(jsonMode);
  if (response.statusCode == 400 && jsonMode) {
    // A strict gateway may reject the optional response_format parameter.
    // Degrade to prompt-only JSON once so such endpoints keep working.
    await response.drain<void>();
    response = await send(false);
  }
  if (response.statusCode != 200) {
    final errorBody = await response.transform(utf8.decoder).join();
    throw LlmHttpException(
      response.statusCode,
      _extractError(errorBody),
      retryAfter: _parseRetryAfter(response.headers),
    );
  }

  final accumulator = OpenAiStreamAccumulator();
  await for (final line
      in response.transform(utf8.decoder).transform(const LineSplitter())) {
    if (!line.startsWith('data: ')) continue;
    final data = line.substring(6).trim();
    if (data == '[DONE]') break;
    if (data.isEmpty) continue;
    for (final event in accumulator.addData(data)) {
      yield event;
    }
  }
  for (final event in accumulator.finish()) {
    yield event;
  }
  final usage = ProviderTokenUsage(
    reasoningTokenCount: accumulator.reasoningTokenCount,
    promptTokenCount: accumulator.promptTokenCount,
    completionTokenCount: accumulator.completionTokenCount,
  );
  yield LlmStreamEvent.diagnostics(
    finishReason: accumulator.finishReason,
    malformedEventCount: accumulator.malformedEventCount,
    reasoningTokenCount: usage.reasoningTokenCount,
    promptTokenCount: usage.promptTokenCount,
    completionTokenCount: usage.completionTokenCount,
  );
}

// ── Anthropic streaming ──────────────────────────────────────────────

Stream<LlmStreamEvent> _streamAnthropic(
  ProviderConfig provider,
  String model,
  String apiKey,
  List<AgentConversationItem> messages,
  HttpClient client,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  AgentReasoningLevel? reasoningLevel,
  bool jsonMode = false,
}) async* {
  final baseUrl = provider.baseUrl ?? 'https://api.anthropic.com';
  final url = '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/v1/messages';

  final apiMessages = _applyAnthropicHistoryCacheBreakpoints(
    AgentProviderTools.anthropicMessages(messages),
  );
  // Anthropic has no response_format parameter; the native JSON technique is
  // an assistant prefill that the model must continue into an object.
  if (jsonMode) {
    apiMessages.add({'role': 'assistant', 'content': '{'});
  }

  final body = <String, dynamic>{
    'model': model,
    'system': _anthropicSystemBlock(systemPrompt),
    'messages': apiMessages,
    'max_tokens': maxOutputTokens ?? provider.maxOutputTokensFor(model),
    'stream': true,
    if (tools.isNotEmpty)
      'tools': _applyAnthropicToolCacheBreakpoint(
        AgentProviderTools.anthropicTools(tools),
      ),
    if (tools.isNotEmpty) 'tool_choice': {'type': 'auto'},
  };
  // Extended thinking is only supported on Claude Sonnet 3.7+ and the v4+
  // Sonnet / Opus families (see _anthropicSupportsThinking) — and it is
  // incompatible with assistant prefill, so JSON mode deliberately wins
  // over thinking for these bounded structured calls.
  final thinkingBudget = switch (reasoningLevel) {
    AgentReasoningLevel.low => 512,
    AgentReasoningLevel.medium => 1024,
    _ => 2048,
  };
  if (!jsonMode &&
      _anthropicSupportsThinking(model) &&
      reasoningLevel != AgentReasoningLevel.disabled &&
      (maxOutputTokens == null || maxOutputTokens > thinkingBudget)) {
    body['thinking'] = {'type': 'enabled', 'budget_tokens': thinkingBudget};
  }

  final request = await client.postUrl(Uri.parse(url));

  _applyGatewayHeaders(request, client, url);
  request.headers.set('Content-Type', 'application/json; charset=utf-8');
  request.headers.set('x-api-key', apiKey);
  request.headers.set('anthropic-version', '2023-06-01');
  request.add(utf8.encode(jsonEncode(body)));
  final response = await request.close();

  if (response.statusCode != 200) {
    final errorBody = await response.transform(utf8.decoder).join();
    throw LlmHttpException(
      response.statusCode,
      _extractError(errorBody),
      retryAfter: _parseRetryAfter(response.headers),
    );
  }

  // The prefill is not echoed back, so the first text delta re-attaches it.
  var prefillPending = jsonMode;
  final toolNames = <String, String>{};
  final toolArguments = <String, StringBuffer>{};
  final thinkingBuffers = <int, StringBuffer>{};
  final thinkingSignatures = <int, String>{};
  String? currentToolId;
  await for (final line
      in response.transform(utf8.decoder).transform(const LineSplitter())) {
    if (!line.startsWith('data: ')) continue;
    final data = line.substring(6).trim();
    if (data.isEmpty) continue;
    try {
      final json = jsonDecode(data) as Map<String, dynamic>;
      if (json['type'] == 'message_start') {
        final diagnostics = _usageDiagnostics(
          ProviderTokenUsage.fromAnthropic(json['message']?['usage']),
        );
        if (diagnostics != null) yield diagnostics;
      } else if (json['type'] == 'message_delta') {
        final diagnostics = _usageDiagnostics(
          ProviderTokenUsage.fromAnthropic(json['usage']),
        );
        if (diagnostics != null) yield diagnostics;
      }
      if (json['type'] == 'content_block_start') {
        final block = json['content_block'] as Map<String, dynamic>?;
        final index = json['index'] as int?;
        if (block?['type'] == 'thinking' && index != null) {
          thinkingBuffers.putIfAbsent(index, StringBuffer.new);
          final signature = block?['signature'] as String?;
          if (signature != null && signature.isNotEmpty) {
            thinkingSignatures[index] = signature;
          }
        }
        if (block?['type'] == 'tool_use') {
          final id = block?['id'] as String?;
          final name = block?['name'] as String?;
          if (id != null && name != null) {
            toolNames[id] = name;
            toolArguments[id] = StringBuffer();
            currentToolId = id;
          }
        }
      } else if (json['type'] == 'content_block_delta') {
        final delta = json['delta'] as Map<String, dynamic>?;
        final index = json['index'] as int?;
        if (delta == null) continue;
        if (delta['type'] == 'input_json_delta') {
          final partial = delta['partial_json'] as String?;
          if (partial != null && currentToolId != null) {
            toolArguments[currentToolId]!.write(partial);
          }
        } else if (delta['type'] == 'thinking_delta') {
          final text = delta['thinking'] as String?;
          if (text != null && text.isNotEmpty) {
            if (index != null) {
              thinkingBuffers.putIfAbsent(index, StringBuffer.new).write(text);
            }
            yield LlmStreamEvent('reasoning', text);
          }
        } else if (delta['type'] == 'signature_delta') {
          final signature = delta['signature'] as String?;
          if (index != null && signature != null && signature.isNotEmpty) {
            thinkingSignatures[index] = signature;
          }
        } else {
          final text = delta['text'] as String?;
          if (text != null && text.isNotEmpty) {
            if (prefillPending) {
              prefillPending = false;
              yield LlmStreamEvent('text', '{$text');
            } else {
              yield LlmStreamEvent('text', text);
            }
          }
        }
      }
    } catch (_) {}
  }
  for (final entry in thinkingBuffers.entries) {
    final thinking = entry.value.toString();
    final signature = thinkingSignatures[entry.key];
    if (thinking.isNotEmpty && signature != null && signature.isNotEmpty) {
      yield LlmStreamEvent(
        'thinking_state',
        '',
        thinkingBlock: AgentThinkingBlock(
          thinking: thinking,
          signature: signature,
        ),
      );
    }
  }
  for (final entry in toolArguments.entries) {
    final call = AgentToolCall.fromRaw(
      id: entry.key,
      name: toolNames[entry.key] ?? '',
      arguments: entry.value.toString(),
    );
    if (call != null) {
      yield LlmStreamEvent('tool_call', '', toolCall: call);
    }
  }
}

// ── Gemini streaming ─────────────────────────────────────────────────

Stream<LlmStreamEvent> _streamGemini(
  ProviderConfig provider,
  String model,
  String apiKey,
  List<AgentConversationItem> messages,
  HttpClient client,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  bool jsonMode = false,
}) async* {
  final baseUrl =
      provider.baseUrl ?? 'https://generativelanguage.googleapis.com/v1beta';
  // `alt=sse` is REQUIRED: without it `:streamGenerateContent` returns a single
  // JSON array (not Server-Sent Events), so the `data: ` prefix parsing below
  // silently yields nothing and the user sees an eternal spinner.
  final url =
      '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/models/$model:streamGenerateContent?alt=sse';

  final contents = AgentProviderTools.geminiContents(messages);

  final body = {
    'system_instruction': {
      'parts': [
        {'text': systemPrompt},
      ],
    },
    'contents': contents,
    'generationConfig': {
      'maxOutputTokens': maxOutputTokens ?? provider.maxOutputTokensFor(model),
      // Gemini's native JSON mode: constrains output to valid JSON.
      if (jsonMode) 'responseMimeType': 'application/json',
    },
    if (tools.isNotEmpty) 'tools': AgentProviderTools.geminiTools(tools),
  };

  final request = await client.postUrl(Uri.parse(url));

  _applyGatewayHeaders(request, client, url);
  request.headers.set('Content-Type', 'application/json; charset=utf-8');
  request.headers.set('x-goog-api-key', apiKey);
  request.add(utf8.encode(jsonEncode(body)));
  final response = await request.close();

  if (response.statusCode != 200) {
    final errorBody = await response.transform(utf8.decoder).join();
    throw LlmHttpException(
      response.statusCode,
      _extractError(errorBody),
      retryAfter: _parseRetryAfter(response.headers),
    );
  }

  var streamToolCallIndex = 0;
  await for (final line
      in response.transform(utf8.decoder).transform(const LineSplitter())) {
    if (!line.startsWith('data: ')) continue;
    final data = line.substring(6).trim();
    if (data.isEmpty) continue;
    try {
      final json = jsonDecode(data) as Map<String, dynamic>;
      final diagnostics = _usageDiagnostics(
        ProviderTokenUsage.fromGemini(json['usageMetadata']),
      );
      if (diagnostics != null) yield diagnostics;
      final candidates = json['candidates'] as List?;
      // Gemini interleaves `usageMetadata`/`promptFeedback` chunks that
      // have no `candidates` at all.  `break` would terminate the WHOLE
      // stream early and lose every following content chunk — so just
      // skip these housekeeping records and keep reading.
      if (candidates == null || candidates.isEmpty) continue;
      final parts = candidates.firstOrNull?['content']?['parts'] as List?;
      if (parts == null) continue;
      for (final part in parts) {
        final function = part['functionCall'];
        if (function is Map) {
          streamToolCallIndex++;
          final call = AgentToolCall.fromRaw(
            id: 'call_gemini_stream_$streamToolCallIndex',
            name: function['name'] as String? ?? '',
            arguments: function['args'],
            thoughtSignature: part['thoughtSignature'] as String?,
          );
          if (call != null) {
            yield LlmStreamEvent('tool_call', '', toolCall: call);
          }
        }
        final text = part['text'] as String?;
        if (text != null && text.isNotEmpty) {
          final isThought = part['thought'] == true;
          yield LlmStreamEvent(isThought ? 'reasoning' : 'text', text);
        }
      }
    } catch (_) {}
  }
}

// Whitelist of Anthropic model name patterns that support the
// `thinking` parameter (extended thinking).  As of 2026 this covers:
//   • claude-sonnet-4-*  /  claude-opus-4-*  (and any 5+)
//   • claude-3-7-sonnet-* (Sonnet 3.7 introduced extended thinking)
// Older 3.x families (3-5-sonnet, 3-haiku, 3-opus) do NOT support it
// and will return 400 if `thinking` is set.  Loose matching on dashes
// keeps the regex robust to date-suffixed model IDs like
// `claude-sonnet-4-5-20250115`.
bool _anthropicSupportsThinking(String model) {
  final m = model.toLowerCase();
  if (RegExp(r'claude-3-7-sonnet').hasMatch(m)) return true;
  if (RegExp(r'claude-(sonnet|opus)-[4-9]\b').hasMatch(m)) return true;
  return false;
}

// ── Ollama (local) ───────────────────────────────────────────────────
//
// We deliberately target the NATIVE `/api/chat` NDJSON endpoint (not
// the OpenAI-compatible `/v1/chat/completions` shim) for two reasons:
//
//   1. First-class `thinking` channel.  Reasoning models served by
//      Ollama (deepseek-r1, qwq, …) emit a separate `message.thinking`
//      field in the NDJSON deltas.  The OpenAI-compat shim folds that
//      into the visible reply, so we'd lose the reasoning/text split
//      that powers the collapsible "thinking" UI.
//
//   2. No fake auth.  Ollama has no auth by default; the OpenAI shim
//      politely ignores a missing `Authorization` header but our
//      shared `_streamOpenAi` always sets `Bearer <apiKey>` and would
//      need a placeholder.  Going native lets `requiresApiKey: false`
//      stay honest end-to-end.
//
// Wire shape per https://github.com/ollama/ollama/blob/main/docs/api.md:
//   POST $baseUrl/api/chat
//   body: {model, messages: [{role, content}], stream: true, options:{...}}
//   response: one JSON object per line, content in `message.content`,
//     reasoning in `message.thinking`, final object has `done: true`.
//
// `parseJsonStream: false` (default) is what makes streaming work — when
// it's true the daemon buffers the WHOLE answer and emits one object.

Object _ollamaThinkValue(String model, AgentReasoningLevel level) {
  final requiresEffort = model.toLowerCase().contains('gpt-oss');
  return switch (level) {
    AgentReasoningLevel.disabled => requiresEffort ? 'low' : false,
    AgentReasoningLevel.low => requiresEffort ? 'low' : true,
    AgentReasoningLevel.medium => requiresEffort ? 'medium' : true,
    AgentReasoningLevel.high => requiresEffort ? 'high' : true,
  };
}

Future<LlmResponse> _callOllama(
  ProviderConfig provider,
  String model,
  List<AgentConversationItem> messages,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  AgentReasoningLevel? reasoningLevel,
  bool jsonMode = false,
}) async {
  final baseUrl = provider.baseUrl ?? 'http://localhost:11434';
  final url = '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/api/chat';

  // System prompt rides at the head of the messages list — same
  // convention as OpenAI's chat format and what the Modelfile expects.
  final apiMessages = <Map<String, Object?>>[
    {'role': 'system', 'content': systemPrompt},
    ...AgentProviderTools.ollamaMessages(messages),
  ];

  final body = {
    'model': model,
    'messages': apiMessages,
    if (tools.isNotEmpty) 'tools': AgentProviderTools.ollamaTools(tools),
    'stream': false,
    if (reasoningLevel != null)
      'think': _ollamaThinkValue(model, reasoningLevel),
    // Ollama's native JSON mode: constrains output to valid JSON.
    if (jsonMode) 'format': 'json',
    'options': {
      'num_predict': maxOutputTokens ?? provider.maxOutputTokensFor(model),
    },
  };

  final client = _createTimeoutHttpClient();
  try {
    final request = await client.postUrl(Uri.parse(url));
    _applyGatewayHeaders(request, client, url);
    request.headers.set('Content-Type', 'application/json; charset=utf-8');
    request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    final responseBody = await response.transform(utf8.decoder).join();

    if (response.statusCode != 200) {
      return LlmResponse(
        text: '',
        error: 'HTTP ${response.statusCode}: ${_extractError(responseBody)}',
      );
    }

    final data = jsonDecode(responseBody) as Map<String, dynamic>;
    final message = data['message'] as Map<String, dynamic>?;
    final text = message?['content'] as String? ?? '';
    return LlmResponse(
      text: text,
      toolCalls: AgentProviderTools.parseOllamaToolCalls(message ?? const {}),
      usage: ProviderTokenUsage(
        promptTokenCount: data['prompt_eval_count'] as int?,
        completionTokenCount: data['eval_count'] as int?,
      ),
    );
  } finally {
    client.close(force: true);
  }
}

Stream<LlmStreamEvent> _streamOllama(
  ProviderConfig provider,
  String model,
  List<AgentConversationItem> messages,
  HttpClient client,
  String systemPrompt, {
  List<AgentToolDefinition> tools = const [],
  int? maxOutputTokens,
  AgentReasoningLevel? reasoningLevel,
  bool jsonMode = false,
}) async* {
  final baseUrl = provider.baseUrl ?? 'http://localhost:11434';
  final url = '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/api/chat';

  final apiMessages = <Map<String, Object?>>[
    {'role': 'system', 'content': systemPrompt},
    ...AgentProviderTools.ollamaMessages(messages),
  ];

  Future<HttpClientResponse> send({required bool includeThink}) async {
    final body = {
      'model': model,
      'messages': apiMessages,
      if (tools.isNotEmpty) 'tools': AgentProviderTools.ollamaTools(tools),
      'stream': true,
      if (includeThink && reasoningLevel != null)
        'think': _ollamaThinkValue(model, reasoningLevel),
      // Ollama's native JSON mode: constrains output to valid JSON.
      if (jsonMode) 'format': 'json',
      'options': {
        'num_predict': maxOutputTokens ?? provider.maxOutputTokensFor(model),
      },
    };
    final request = await client.postUrl(Uri.parse(url));
    _applyGatewayHeaders(request, client, url);
    request.headers.set('Content-Type', 'application/json; charset=utf-8');
    request.add(utf8.encode(jsonEncode(body)));
    return request.close();
  }

  var response = await send(includeThink: reasoningLevel != null);
  // Local models that do not support thinking reject `think` with HTTP 400.
  // Retry once without `think` so defaulting to high reasoning never breaks
  // non-reasoning Ollama models.
  if (response.statusCode == 400 && reasoningLevel != null) {
    await response.drain<void>();
    response = await send(includeThink: false);
  }

  if (response.statusCode != 200) {
    final errorBody = await response.transform(utf8.decoder).join();
    throw LlmHttpException(
      response.statusCode,
      _extractError(errorBody),
      retryAfter: _parseRetryAfter(response.headers),
    );
  }

  // NDJSON: one JSON object per line, no `data:` prefix, no `[DONE]`
  // sentinel.  The terminating object carries `done: true` (we don't
  // need to look at it — the stream just ends).  `LineSplitter` is
  // safe here because Ollama emits a literal `\n` between objects.
  var callCount = 0;
  var malformedEventCount = 0;
  await for (final line
      in response.transform(utf8.decoder).transform(const LineSplitter())) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    try {
      final json = jsonDecode(trimmed) as Map<String, dynamic>;
      if (json['error'] != null) {
        throw LlmHttpException(200, json['error'].toString());
      }
      yield LlmStreamEvent.diagnostics(
        finishReason: json['done_reason'] as String?,
        malformedEventCount: malformedEventCount,
        promptTokenCount: json['prompt_eval_count'] as int?,
        completionTokenCount: json['eval_count'] as int?,
      );
      final message = json['message'] as Map<String, dynamic>?;
      if (message == null) continue;
      final calls = AgentProviderTools.parseOllamaToolCalls(
        message,
        startIndex: callCount,
      );
      callCount += (message['tool_calls'] as List?)?.length ?? 0;
      final invalidCalls =
          ((message['tool_calls'] as List?)?.length ?? 0) - calls.length;
      if (invalidCalls > 0) {
        malformedEventCount += invalidCalls;
        yield LlmStreamEvent.diagnostics(
          malformedEventCount: malformedEventCount,
        );
      }
      for (final call in calls) {
        yield LlmStreamEvent('tool_call', '', toolCall: call);
      }
      // Reasoning-model thinking channel: only present on r1/qwq/etc.
      // Yield BEFORE text so the order matches the wire order (Ollama
      // sometimes packs both into the same delta on completion).
      final thinking = message['thinking'] as String?;
      if (thinking != null && thinking.isNotEmpty) {
        yield LlmStreamEvent('reasoning', thinking);
      }
      final content = message['content'] as String?;
      if (content != null && content.isNotEmpty) {
        yield LlmStreamEvent('text', content);
      }
    } on FormatException {
      malformedEventCount++;
      yield LlmStreamEvent.diagnostics(
        malformedEventCount: malformedEventCount,
      );
    }
  }
}

// ── Gateway routing headers ─────────────────────────────────────────────

/// Fallback per-process session id (used when the caller has no conversation).
///  OpenCode's gateway (opencode.ai) rejects
/// requests without `x-opencode-session` ("cannot be routed efficiently"),
/// and a stable id per app run lets it keep a conversation on one backend.
final String _gatewaySessionId = () {
  final rnd = Random.secure();
  final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
  return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}();

/// Adds provider-gateway specific headers; a no-op for other hosts.
void _applyGatewayHeaders(
  HttpClientRequest request,
  HttpClient client,
  String url,
) {
  final host = (Uri.tryParse(url)?.host ?? '').toLowerCase();
  if (host == 'opencode.ai' || host.endsWith('.opencode.ai')) {
    request.headers.set(
      'x-opencode-session',
      agentClientSessionIds[client] ?? _gatewaySessionId,
    );
  }
}
