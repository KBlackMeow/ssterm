import 'agent_tool_contract.dart';
import '../models/mcp_server_config.dart';

/// The single source of truth for tools SSTerm can expose to an LLM.
///
/// Provider adapters translate these definitions to their native API shapes;
/// legacy models continue to receive the existing textual protocol separately.
class AgentToolRegistry {
  final List<AgentToolDefinition> definitions;
  final Map<String, McpTool> _mcpToolsByNativeName;

  AgentToolRegistry._(this.definitions, this._mcpToolsByNativeName);

  /// Constructs a registry directly from an explicit list of built-in
  /// [definitions] (for example, isolated read-only subagents).
  factory AgentToolRegistry.fromDefinitions(
    List<AgentToolDefinition> definitions,
  ) => AgentToolRegistry._(List.unmodifiable(definitions), const {});

  List<String> get names => definitions.map((tool) => tool.name).toList();

  AgentToolDefinition? byName(String name) {
    for (final tool in definitions) {
      if (tool.name == name) return tool;
    }
    return null;
  }

  /// Restricts a first native-tool request to a focused subset. Shell and a
  /// structured question remain available so the Agent can always take a safe
  /// next step or ask for missing authority.
  AgentToolRegistry limitedTo(
    Set<String> allowedNames, {
    bool strict = false,
  }) {
    const required = {'bash', 'ask_user_question'};
    final allowed = {
      if (!strict) ...required,
      ...allowedNames,
      if (allowedNames.contains('mcp')) ..._mcpToolsByNativeName.keys,
    };
    return AgentToolRegistry._(
      List.unmodifiable(
        definitions.where((definition) => allowed.contains(definition.name)),
      ),
      _mcpToolsByNativeName,
    );
  }

  /// Converts a provider-visible function call to the canonical runtime shape
  /// understood by the executor:
  /// - wraps MCP tools into the `mcp` bridge call while normalizing params,
  /// - normalizes built-in tool arguments (stripping optional nulls, coercing
  ///   safe scalar mismatches, and filling schema-declared defaults).
  AgentToolCall normalizeToolCall(AgentToolCall call) {
    final mcpTool = _mcpToolsByNativeName[call.name];
    if (mcpTool != null) {
      final definition = byName(call.name);
      final normalizedParams = definition == null
          ? call.arguments
          : definition.normalizeArguments(call.arguments);
      return AgentToolCall.fromRaw(
        id: call.id,
        name: 'mcp',
        providerName: call.providerName ?? call.name,
        thoughtSignature: call.thoughtSignature,
        providerArguments: call.providerArguments ?? call.arguments,
        arguments: {
          'server': mcpTool.serverId,
          'tool': mcpTool.name,
          'params': normalizedParams,
        },
      )!;
    }
    final definition = byName(call.name);
    if (definition == null) return call;
    final normalized = definition.normalizeArguments(call.arguments);
    return call.withNormalizedArguments(normalized);
  }

  factory AgentToolRegistry.build({
    bool webSearchEnabled = false,
    bool fileWriteEnabled = false,
    bool skillsEnabled = false,
    bool planEnabled = false,
    bool notesEnabled = false,
    bool exploreEnabled = false,
    bool imageInputEnabled = true,
    Iterable<McpTool> mcpTools = const [],
  }) {
    final mcpToolsByNativeName = <String, McpTool>{};
    final definitions = <AgentToolDefinition>[
      const AgentToolDefinition(
        name: 'bash',
        description:
            "Run one non-interactive command in the Agent's background shell.",
        parameters: {
          'command': AgentToolParameter.string(
            required: true,
            description: 'The shell command to run.',
          ),
          'reason': AgentToolParameter.string(
            required: true,
            description:
                'One short sentence explaining why this command is needed.',
          ),
          'risk_level': AgentToolParameter.stringEnum(
            required: true,
            values: ['normal', 'warning', 'dangerous'],
            description:
                'Command impact: normal (read-only/minimal), warning '
                '(local recoverable side effect), or dangerous '
                '(broad, irreversible, or high-cost impact).',
          ),
          'risk_reason': AgentToolParameter.string(
            required: true,
            description: 'One short sentence explaining the risk level.',
          ),
        },
      ),
      const AgentToolDefinition(
        name: 'ask_user_question',
        description:
            'Ask the user to choose between a small set of concrete options.',
        parameters: {
          'question': AgentToolParameter.string(required: true),
          'header': AgentToolParameter.string(required: true),
          'options': AgentToolParameter.array(
            required: true,
            items: {
              'type': 'object',
              'properties': {
                'label': {'type': 'string'},
                'description': {'type': 'string'},
              },
              'required': ['label', 'description'],
              'additionalProperties': false,
            },
          ),
        },
      ),
      if (imageInputEnabled)
        const AgentToolDefinition(
          name: 'read_image',
          description:
              'Read one local image from the current workspace and inspect it '
              'visually. Supports PNG, JPEG, GIF, WebP, and BMP. Never use it '
              'for text, source code, SQL, or other non-image files; use bash '
              'instead.',
          parameters: {
            'path': AgentToolParameter.string(
              required: true,
              description: 'Absolute or workspace-relative path to the image.',
            ),
          },
        ),
      const AgentToolDefinition(
        name: 'read_file',
        description:
            'Read a bounded slice of a text file in the active local or SSH '
            'workspace, either by 1-based line range (start_line/end_line) or '
            'by byte offset. Defaults to reading from the beginning (offset=0) '
            'when neither offset nor start_line is supplied.',
        parameters: {
          'path': AgentToolParameter.string(required: true),
          'offset': AgentToolParameter.integer(
            description: '0-based byte offset to start reading (default 0).',
          ),
          'start_line': AgentToolParameter.integer(
            description: '1-based starting line number for line-range reading.',
          ),
          'end_line': AgentToolParameter.integer(
            description:
                '1-based inclusive ending line number (defaults start_line to 1 if omitted).',
          ),
          'max_bytes': AgentToolParameter.integer(
            description: 'Maximum bytes to return for this slice.',
          ),
        },
      ),
      const AgentToolDefinition(
        name: 'grep_file',
        description:
            'Search one text file in the active local or SSH workspace for a '
            'literal string or regular expression. Returns line numbers and at '
            'most 50 matches per 1 MiB slice from offset.',
        parameters: {
          'path': AgentToolParameter.string(required: true),
          'pattern': AgentToolParameter.string(required: true),
          'ignore_case': AgentToolParameter.boolean(defaultValue: false),
          'regex': AgentToolParameter.boolean(defaultValue: false),
          'offset': AgentToolParameter.integer(defaultValue: 0),
        },
      ),
      const AgentToolDefinition(
        name: 'read_output',
        description:
            'Read a bounded byte range from a previous command '
            'output artifact. Use its opaque id and an offset; each call '
            'returns at most 8192 bytes.',
        parameters: {
          'id': AgentToolParameter.string(required: true),
          'offset': AgentToolParameter.integer(required: true),
          'max_bytes': AgentToolParameter.integer(),
        },
      ),
      const AgentToolDefinition(
        name: 'grep_output',
        description:
            'Search a stored command or MCP output artifact by literal string '
            'or regex without paging through the full artifact.',
        parameters: {
          'id': AgentToolParameter.string(required: true),
          'pattern': AgentToolParameter.string(required: true),
          'ignore_case': AgentToolParameter.boolean(defaultValue: false),
          'regex': AgentToolParameter.boolean(defaultValue: false),
        },
      ),
      const AgentToolDefinition(
        name: 'list_dir',
        description:
            'List files and subdirectories in one directory of the active '
            'local or SSH workspace.',
        parameters: {
          'path': AgentToolParameter.string(required: true),
          'max_entries': AgentToolParameter.integer(defaultValue: 200),
          'include_hidden': AgentToolParameter.boolean(defaultValue: false),
        },
      ),
      const AgentToolDefinition(
        name: 'glob_files',
        description:
            'Find files matching a glob pattern (e.g. "**/*.dart" or "*.conf") '
            'under a directory in the active local or SSH workspace.',
        parameters: {
          'pattern': AgentToolParameter.string(required: true),
          'path': AgentToolParameter.string(),
          'max_results': AgentToolParameter.integer(defaultValue: 200),
        },
      ),
      const AgentToolDefinition(
        name: 'grep_dir',
        description:
            'Search text across files under a directory in the active local or '
            'SSH workspace, returning file:line matches.',
        parameters: {
          'pattern': AgentToolParameter.string(required: true),
          'path': AgentToolParameter.string(),
          'glob': AgentToolParameter.string(),
          'ignore_case': AgentToolParameter.boolean(defaultValue: false),
          'regex': AgentToolParameter.boolean(defaultValue: false),
          'max_matches': AgentToolParameter.integer(defaultValue: 50),
        },
      ),
      const AgentToolDefinition(
        name: 'list_sessions',
        description:
            'List other saved or active Agent sessions across tabs (excludes '
            'the current session). Useful for seeing what other tabs are '
            'working on or finding past conversations by title.',
        parameters: {
          'query': AgentToolParameter.string(
            description: 'Optional case-insensitive title filter.',
          ),
          'limit': AgentToolParameter.integer(
            defaultValue: 20,
            description: 'Maximum number of sessions to return (1-50).',
          ),
        },
      ),
      const AgentToolDefinition(
        name: 'search_sessions',
        description:
            'Search across other historical or active Agent sessions (titles, '
            'messages, plans, and redacted tool summaries) to recall past '
            'experience, fixes, or work done in another tab.',
        parameters: {
          'query': AgentToolParameter.string(
            required: true,
            description: 'Keyword(s) to search for across other sessions.',
          ),
          'limit': AgentToolParameter.integer(
            defaultValue: 10,
            description: 'Maximum number of matching sessions to return (1-25).',
          ),
        },
      ),
      const AgentToolDefinition(
        name: 'read_session',
        description:
            'Read a bounded, redacted read-only snapshot of another Agent '
            'session (messages, plan, and tool summaries) by session_id.',
        parameters: {
          'session_id': AgentToolParameter.string(
            required: true,
            description: 'The session_id returned by list_sessions or search_sessions.',
          ),
          'offset': AgentToolParameter.integer(
            defaultValue: 0,
            description: '0-based message index to start reading from.',
          ),
          'limit': AgentToolParameter.integer(
            defaultValue: 20,
            description: 'Maximum number of messages to return (1-64).',
          ),
        },
      ),
    ];

    if (webSearchEnabled) {
      definitions.add(
        const AgentToolDefinition(
          name: 'web_search',
          description: 'Search the public web for current information.',
          parameters: {'query': AgentToolParameter.string(required: true)},
        ),
      );
    }
    if (fileWriteEnabled) {
      definitions.addAll(const [
        AgentToolDefinition(
          name: 'write_file',
          description: 'Propose an atomic create or replacement of one file.',
          parameters: {
            'path': AgentToolParameter.string(required: true),
            'content': AgentToolParameter.string(required: true),
          },
        ),
        AgentToolDefinition(
          name: 'edit_file',
          description: 'Propose a precise replacement in one existing file.',
          parameters: {
            'path': AgentToolParameter.string(required: true),
            'old_string': AgentToolParameter.string(required: true),
            'new_string': AgentToolParameter.string(required: true),
            'replace_all': AgentToolParameter.boolean(defaultValue: false),
          },
        ),
      ]);
    }
    if (planEnabled) {
      definitions.add(
        const AgentToolDefinition(
          name: 'update_plan',
          description:
              'Track progress on a task that needs several steps. Send the '
              'full step list every time; keep exactly one step in_progress '
              'and mark steps completed as soon as they are done.',
          parameters: {
            'steps': AgentToolParameter.array(
              required: true,
              items: {
                'type': 'object',
                'properties': {
                  'step': {'type': 'string'},
                  'status': {
                    'type': 'string',
                    'enum': ['pending', 'in_progress', 'completed'],
                  },
                },
                'required': ['step', 'status'],
                'additionalProperties': false,
              },
            ),
          },
        ),
      );
    }
    if (notesEnabled) {
      definitions.add(
        const AgentToolDefinition(
          name: 'update_notes',
          description:
              'Update the task-isolated working memory file (separate from '
              'update_plan). Pass only the sections you want to update; '
              'omitted sections keep their existing content. Use on long '
              'tasks to persist verified findings, ruled-out dead ends, '
              'key files/artifacts, and the next step across compactions.',
          parameters: {
            'goal': AgentToolParameter.string(
              description: 'Original user goal and hard constraints.',
            ),
            'verified_findings': AgentToolParameter.string(
              description: 'Verified facts, observations, and evidence.',
            ),
            'ruled_out': AgentToolParameter.string(
              description:
                  'Failed hypotheses or dead ends that should not be repeated.',
            ),
            'key_files': AgentToolParameter.string(
              description: 'Important file paths, commands, or out-* artifact IDs.',
            ),
            'next_step': AgentToolParameter.string(
              description: 'Current checkpoint and concrete next step.',
            ),
          },
        ),
      );
    }
    if (exploreEnabled) {
      definitions.add(
        const AgentToolDefinition(
          name: 'explore',
          description:
              'Delegate a read-only multi-file or multi-directory investigation '
              'to an isolated subagent. The subagent can only use read-only '
              'tools (no edits, no destructive commands) and returns a compact '
              'structured evidence report so raw large outputs do not bloat '
              'the main conversation context. Multiple explore calls may run '
              'concurrently.',
          parameters: {
            'task': AgentToolParameter.string(
              required: true,
              description: 'Concrete read-only question or investigation goal.',
            ),
            'scope': AgentToolParameter.string(
              description:
                  'Optional directory paths, files, or log locations to focus on.',
            ),
          },
        ),
      );
    }
    if (skillsEnabled) {
      definitions.add(
        const AgentToolDefinition(
          name: 'use_skill',
          description: 'Load one installed agent skill by id.',
          parameters: {'skill_id': AgentToolParameter.string(required: true)},
        ),
      );
    }
    for (final mcpTool in mcpTools) {
      var nativeName = _nativeMcpName(mcpTool.qualifiedName);
      var collision = 2;
      while (mcpToolsByNativeName.containsKey(nativeName)) {
        nativeName = _withCollisionSuffix(
          _nativeMcpName(mcpTool.qualifiedName),
          collision++,
        );
      }
      mcpToolsByNativeName[nativeName] = mcpTool;
      definitions.add(
        AgentToolDefinition(
          name: nativeName,
          description: mcpTool.description.isEmpty
              ? 'Call ${mcpTool.name} on the ${mcpTool.serverName} MCP server.'
              : mcpTool.description,
          inputSchema: mcpTool.inputSchema,
          // MCP servers may return valid JSON Schema that does not satisfy
          // OpenAI's narrower strict-mode subset.
          strict: false,
        ),
      );
    }
    return AgentToolRegistry._(
      List.unmodifiable(definitions),
      Map.unmodifiable(mcpToolsByNativeName),
    );
  }

  static String _nativeMcpName(String qualifiedName) {
    final safe = qualifiedName.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    if (safe.length <= 64) return safe;
    final hash = _fnv1a32(qualifiedName).toRadixString(16).padLeft(8, '0');
    return '${safe.substring(0, 55)}_$hash';
  }

  static String _withCollisionSuffix(String base, int collision) {
    final suffix = '_$collision';
    final prefixLength = 64 - suffix.length;
    return '${base.substring(0, base.length.clamp(0, prefixLength))}$suffix';
  }

  static int _fnv1a32(String value) {
    var hash = 0x811c9dc5;
    for (final byte in value.codeUnits) {
      hash ^= byte;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash;
  }
}
