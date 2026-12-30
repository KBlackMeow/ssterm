import 'dart:convert';

import 'agent_stream_degeneration_guard.dart';
import 'agent_tool_contract.dart';

/// Translates the shared tool contract to native provider shapes and parses
/// native responses back to [AgentToolCall].
class AgentProviderTools {
  AgentProviderTools._();

  static List<Map<String, Object?>> openAiTools(
    Iterable<AgentToolDefinition> definitions,
  ) => [
    for (final definition in definitions)
      {
        'type': 'function',
        'function': {
          'name': definition.name,
          'description': definition.description,
          'parameters': definition.toJsonSchema(),
          'strict': definition.isOpenAiStrictCompatible,
        },
      },
  ];

  static List<Map<String, Object?>> anthropicTools(
    Iterable<AgentToolDefinition> definitions,
  ) => [
    for (final definition in definitions)
      {
        'name': definition.name,
        'description': definition.description,
        'input_schema': definition.toJsonSchema(),
      },
  ];

  static List<Map<String, Object?>> geminiTools(
    Iterable<AgentToolDefinition> definitions,
  ) => [
    {
      'functionDeclarations': [
        for (final definition in definitions)
          {
            'name': definition.name,
            'description': definition.description,
            'parameters': _geminiSchema(definition.toJsonSchema()),
          },
      ],
    },
  ];

  /// Gemini's function-declaration schema is JSON-Schema-like, but it does
  /// not recognise OpenAI strict-mode's `additionalProperties` keyword.
  /// Strip it at every depth because tool parameter arrays can nest objects.
  static Object? _geminiSchema(Object? value) {
    if (value is Map) {
      return {
        for (final entry in value.entries)
          if (entry.key != 'additionalProperties')
            entry.key.toString(): _geminiSchema(entry.value),
      };
    }
    if (value is Iterable) return value.map(_geminiSchema).toList();
    return value;
  }

  /// Returns [transcript] with a synthetic error result answering every
  /// assistant tool call that never received one.
  ///
  /// Providers reject requests that contain a dangling native tool call
  /// (OpenAI: "assistant tool_calls must be followed by a tool message",
  /// Anthropic: "tool_use requires a tool_result"), and the answer must
  /// arrive in the item directly after the call — a `tool` message after a
  /// `user` message is rejected just the same. So the synthetic item is
  /// inserted right after the unanswered call, not appended at the end.
  ///
  /// Without this, any turn abandoned before its results were recorded —
  /// user stop, rejection, budget cap, task-complete marker, or an exception
  /// in the executor — poisons every subsequent request in the session.
  /// Answering at serialization time keeps the wire transcript valid no
  /// matter how the turn ended, including sessions restored from disk
  /// mid-dangling.
  static List<AgentConversationItem> answeredTranscript(
    Iterable<AgentConversationItem> transcript,
  ) {
    final items = transcript.toList(growable: false);
    final out = <AgentConversationItem>[];
    var changed = false;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      out.add(item);
      if (item.toolCalls.isEmpty) continue;
      final next = i + 1 < items.length ? items[i + 1] : null;
      final answered = next?.toolResults ?? const <AgentToolResult>[];
      final answeredIds = answered.map((result) => result.toolCallId).toSet();
      final missing = item.toolCalls
          .where((call) => !answeredIds.contains(call.id))
          .toList(growable: false);
      if (missing.isEmpty) continue;
      changed = true;
      // The merged item below replaces a partially-answering `next`; skip it
      // so its results are not sent twice.
      if (next != null && next.toolResults.isNotEmpty) i++;
      out.add(
        AgentConversationItem.toolResults([
          ...answered,
          for (final call in missing)
            AgentToolResult(
              toolCallId: call.id,
              content:
                  '[Tool call was not executed: the conversation stopped '
                  'before its result was recorded.]',
              isError: true,
            ),
        ]),
      );
    }
    return changed ? List.unmodifiable(out) : items;
  }

  /// Serializes the shared transcript to OpenAI Chat Completions messages.
  ///
  /// When [includeReasoningContent] is true, any stored `reasoningContent` is
  /// sanitized and attached. When [requireReasoningContent] is also true (e.g.
  /// DeepSeek thinking mode), assistant tool-call turns without recorded
  /// reasoning still emit `'reasoning_content': ''` so strict provider
  /// validation does not reject the continuation with HTTP 400.
  static List<Map<String, Object?>> openAiMessages(
    Iterable<AgentConversationItem> transcript, {
    bool includeReasoningContent = false,
    bool requireReasoningContent = false,
  }) => [
    for (final item in answeredTranscript(transcript))
      if (item.role != null)
        {
          'role': item.role!,
          'content': item.images.isEmpty
              ? item.content ?? ''
              : [
                  {'type': 'text', 'text': item.content ?? ''},
                  for (final image in item.images)
                    {
                      'type': 'image_url',
                      'image_url': {
                        'url':
                            'data:${image.mimeType};base64,${image.base64Data}',
                      },
                    },
                ],
        }
      else if (item.toolCalls.isNotEmpty)
        {
          'role': 'assistant',
          'content': item.content,
          if (includeReasoningContent &&
              (item.reasoningContent != null || requireReasoningContent))
            'reasoning_content': item.reasoningContent == null
                ? ''
                : AgentStreamDegenerationGuard.sanitizeReasoning(
                    item.reasoningContent!,
                  ),
          'tool_calls': [
            for (final call in item.toolCalls)
              {
                'id': call.id,
                'type': 'function',
                'function': {
                  'name': call.providerName ?? call.name,
                  'arguments': jsonEncode(
                    call.providerArguments ?? call.arguments,
                  ),
                },
              },
          ],
        }
      else if (item.toolResults.isNotEmpty) ...[
        // Every `tool` message must directly follow the assistant tool_calls
        // message, so images (which can only ride in a `user` message) are
        // gathered into a single user message after the last tool result.
        for (final result in item.toolResults)
          {
            'role': 'tool',
            'tool_call_id': result.toolCallId,
            'content': result.content,
          },
        if (item.toolResults.any((result) => result.images.isNotEmpty))
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Inspect the attached image.'},
              for (final result in item.toolResults)
                for (final image in result.images)
                  {
                    'type': 'image_url',
                    'image_url': {
                      'url':
                          'data:${image.mimeType};base64,${image.base64Data}',
                    },
                  },
            ],
          },
      ],
  ];

  /// Serializes the shared transcript to Anthropic Messages content blocks.
  /// Merges consecutive `user` turns (for example, a pinned goal followed by a
  /// compaction summary) because Anthropic requires alternating roles.
  static List<Map<String, Object?>> anthropicMessages(
    Iterable<AgentConversationItem> transcript,
  ) {
    final raw = <Map<String, Object?>>[
      for (final item in answeredTranscript(transcript))
        if (item.role != null)
          {
            'role': item.role!,
            'content': item.images.isEmpty
                ? item.content ?? ''
                : [
                    {'type': 'text', 'text': item.content ?? ''},
                    for (final image in item.images)
                      {
                        'type': 'image',
                        'source': {
                          'type': 'base64',
                          'media_type': image.mimeType,
                          'data': image.base64Data,
                        },
                      },
                  ],
          }
        else if (item.toolCalls.isNotEmpty)
          {
            'role': 'assistant',
            'content': [
              for (final thinking in item.thinkingBlocks)
                thinking.toAnthropicJson(),
              if (item.content != null && item.content!.isNotEmpty)
                {'type': 'text', 'text': item.content},
              for (final call in item.toolCalls)
                {
                  'type': 'tool_use',
                  'id': call.id,
                  'name': call.providerName ?? call.name,
                  'input': call.providerArguments ?? call.arguments,
                },
            ],
          }
        else if (item.toolResults.isNotEmpty)
          {
            'role': 'user',
            'content': [
              for (final result in item.toolResults)
                {
                  'type': 'tool_result',
                  'tool_use_id': result.toolCallId,
                  'content': result.images.isEmpty
                      ? result.content
                      : [
                          {'type': 'text', 'text': result.content},
                          for (final image in result.images)
                            {
                              'type': 'image',
                              'source': {
                                'type': 'base64',
                                'media_type': image.mimeType,
                                'data': image.base64Data,
                              },
                            },
                        ],
                  if (result.isError) 'is_error': true,
                },
            ],
          },
    ];
    final merged = <Map<String, Object?>>[];
    for (final msg in raw) {
      if (merged.isNotEmpty &&
          merged.last['role'] == 'user' &&
          msg['role'] == 'user') {
        final prevBlocks = _anthropicContentBlocks(merged.last['content']);
        final nextBlocks = _anthropicContentBlocks(msg['content']);
        merged[merged.length - 1] = {
          'role': 'user',
          'content': [...prevBlocks, ...nextBlocks],
        };
      } else {
        merged.add(msg);
      }
    }
    return merged;
  }

  static List<Map<String, Object?>> _anthropicContentBlocks(Object? content) {
    if (content is List) {
      return content.whereType<Map<String, Object?>>().toList();
    }
    if (content is String) {
      return [
        {'type': 'text', 'text': content},
      ];
    }
    return const [];
  }

  /// Serializes the shared transcript to Gemini `contents`.
  static List<Map<String, Object?>> geminiContents(
    Iterable<AgentConversationItem> transcript,
  ) {
    final namesByCallId = <String, String>{};
    final contents = <Map<String, Object?>>[];
    for (final item in answeredTranscript(transcript)) {
      if (item.role != null) {
        contents.add({
          'role': item.role == 'assistant' ? 'model' : 'user',
          'parts': [
            {'text': item.content ?? ''},
            for (final image in item.images)
              {
                'inlineData': {
                  'mimeType': image.mimeType,
                  'data': image.base64Data,
                },
              },
          ],
        });
      } else if (item.toolCalls.isNotEmpty) {
        for (final call in item.toolCalls) {
          namesByCallId[call.id] = call.providerName ?? call.name;
        }
        contents.add({
          'role': 'model',
          'parts': [
            if (item.content != null && item.content!.isNotEmpty)
              {'text': item.content},
            for (final call in item.toolCalls)
              {
                'functionCall': {
                  'name': call.providerName ?? call.name,
                  'args': call.providerArguments ?? call.arguments,
                },
                if (call.thoughtSignature != null)
                  'thoughtSignature': call.thoughtSignature,
              },
          ],
        });
      } else if (item.toolResults.isNotEmpty) {
        contents.add({
          'role': 'user',
          'parts': [
            for (final result in item.toolResults)
              {
                'functionResponse': {
                  'name': namesByCallId[result.toolCallId] ?? 'unknown_tool',
                  'response': {
                    'tool_call_id': result.toolCallId,
                    'content': result.content,
                    if (result.isError) 'is_error': true,
                  },
                },
              },
            for (final image in item.toolResults.expand(
              (result) => result.images,
            ))
              {
                'inlineData': {
                  'mimeType': image.mimeType,
                  'data': image.base64Data,
                },
              },
          ],
        });
      }
    }
    return contents;
  }

  /// Native Ollama chat messages. Ollama expects base64 image payloads in an
  /// `images` array on the message rather than OpenAI's content parts.
  static List<Map<String, Object?>> ollamaTools(
    Iterable<AgentToolDefinition> definitions,
  ) => [
    for (final definition in definitions)
      {
        'type': 'function',
        'function': {
          'name': definition.name,
          'description': definition.description,
          'parameters': definition.toJsonSchema(),
        },
      },
  ];

  static List<Map<String, Object?>> ollamaMessages(
    Iterable<AgentConversationItem> transcript,
  ) {
    final namesById = <String, String>{};
    final messages = <Map<String, Object?>>[];
    for (final item in answeredTranscript(transcript)) {
      if (item.role != null) {
        messages.add({
          'role': item.role!,
          'content': item.content ?? '',
          if (item.images.isNotEmpty)
            'images': [for (final image in item.images) image.base64Data],
        });
      } else if (item.toolCalls.isNotEmpty) {
        for (final call in item.toolCalls) {
          namesById[call.id] = call.providerName ?? call.name;
        }
        messages.add({
          'role': 'assistant',
          'content': item.content ?? '',
          if (item.reasoningContent != null)
            'thinking': AgentStreamDegenerationGuard.sanitizeReasoning(
              item.reasoningContent!,
            ),
          'tool_calls': [
            for (final call in item.toolCalls)
              {
                'type': 'function',
                'function': {
                  'name': call.providerName ?? call.name,
                  'arguments': call.providerArguments ?? call.arguments,
                },
              },
          ],
        });
      } else {
        for (final result in item.toolResults) {
          messages.add({
            'role': 'tool',
            'tool_name': namesById[result.toolCallId] ?? 'unknown_tool',
            'content': result.content,
            if (result.images.isNotEmpty)
              'images': [for (final image in result.images) image.base64Data],
          });
        }
      }
    }
    return messages;
  }

  /// Ollama emits complete function calls with object arguments, including
  /// during streaming. Its wire protocol does not require call ids.
  static List<AgentToolCall> parseOllamaToolCalls(
    Map<String, dynamic> message, {
    int startIndex = 0,
  }) {
    final rawCalls = message['tool_calls'];
    if (rawCalls is! List) return const [];
    final calls = <AgentToolCall>[];
    for (var index = 0; index < rawCalls.length; index++) {
      final raw = rawCalls[index];
      if (raw is! Map || raw['function'] is! Map) continue;
      final function = raw['function'] as Map;
      final call = AgentToolCall.fromRaw(
        id: raw['id'] is String
            ? raw['id'] as String
            : 'call_ollama_${startIndex + index + 1}',
        name: function['name'] is String ? function['name'] as String : '',
        arguments: function['arguments'],
      );
      if (call != null) calls.add(call);
    }
    return calls;
  }

  static List<AgentToolCall> parseOpenAiToolCalls(
    Map<String, dynamic> response,
  ) {
    final choices = response['choices'];
    if (choices is! List || choices.isEmpty) return const [];
    final message = (choices.first as Map?)?['message'];
    final rawCalls = (message as Map?)?['tool_calls'];
    if (rawCalls is! List) return const [];
    final calls = <AgentToolCall>[];
    for (final raw in rawCalls) {
      if (raw is! Map) continue;
      final function = raw['function'];
      if (function is! Map) continue;
      final call = AgentToolCall.fromRaw(
        id: raw['id'] as String? ?? 'call_openai_${calls.length + 1}',
        name: function['name'] as String? ?? '',
        arguments: function['arguments'],
      );
      if (call != null) calls.add(call);
    }
    return calls;
  }

  static List<AgentToolCall> parseAnthropicToolCalls(
    Map<String, dynamic> response,
  ) {
    final content = response['content'];
    if (content is! List) return const [];
    final calls = <AgentToolCall>[];
    for (final raw in content) {
      if (raw is! Map || raw['type'] != 'tool_use') continue;
      final call = AgentToolCall.fromRaw(
        id: raw['id'] as String? ?? 'call_anthropic_${calls.length + 1}',
        name: raw['name'] as String? ?? '',
        arguments: raw['input'],
      );
      if (call != null) calls.add(call);
    }
    return calls;
  }

  static List<AgentToolCall> parseGeminiToolCalls(
    Map<String, dynamic> response,
  ) {
    final candidates = response['candidates'];
    if (candidates is! List) return const [];
    final calls = <AgentToolCall>[];
    for (final candidate in candidates) {
      final parts = (candidate as Map?)?['content']?['parts'];
      if (parts is! List) continue;
      for (final part in parts) {
        final partMap = part as Map?;
        final function = partMap?['functionCall'];
        if (function is! Map) continue;
        final call = AgentToolCall.fromRaw(
          id: 'call_gemini_${calls.length + 1}',
          name: function['name'] as String? ?? '',
          arguments: function['args'],
          thoughtSignature: partMap?['thoughtSignature'],
        );
        if (call != null) calls.add(call);
      }
    }
    return calls;
  }
}
