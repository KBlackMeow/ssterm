/// Classifies file paths and shell command path references for Agent
/// sensitive-data protection and high-risk write warnings.
///
/// Pure Dart (no Flutter dependency) so it can be reused across read tools,
/// write/edit proposals, command risk classification, and unit tests.
library;

enum SensitivePathAction { allow, confirm, block }

class SensitivePathVerdict {
  const SensitivePathVerdict.allow()
    : action = SensitivePathAction.allow,
      reason = null;

  const SensitivePathVerdict.confirm(String this.reason)
    : action = SensitivePathAction.confirm;

  const SensitivePathVerdict.block(String this.reason)
    : action = SensitivePathAction.block;

  final SensitivePathAction action;
  final String? reason;

  bool get isAllowed => action == SensitivePathAction.allow;
  bool get isBlocked => action == SensitivePathAction.block;
  bool get needsConfirmation => action == SensitivePathAction.confirm;
}

class SensitivePathPolicy {
  SensitivePathPolicy._();

  static const _benignEnvTemplates = {
    '.env.example',
    '.env.sample',
    '.env.template',
    '.env.dist',
    '.env.schema',
    '.env.defaults',
  };

  static const _privateKeyFilenames = {
    'id_rsa',
    'id_dsa',
    'id_ecdsa',
    'id_ed25519',
    'id_ed25519_sk',
    'id_ecdsa_sk',
  };

  static const _privateKeyExtensions = {'.pem', '.key', '.p12', '.pfx'};

  static const _startupFiles = {
    '.bashrc',
    '.bash_profile',
    '.bash_login',
    '.zshrc',
    '.zprofile',
    '.zshenv',
    '.zlogin',
    '.profile',
  };

  /// Evaluates whether [rawPath] may be read automatically, requires user
  /// confirmation, or must be blocked outright.
  static SensitivePathVerdict assessReadPath(
    String rawPath, {
    String? homeDir,
  }) {
    final normalized = _normalizePath(rawPath, homeDir: homeDir);
    final lower = normalized.toLowerCase();
    final basename = _basename(lower);

    // Hard block SSTerm's own credential and internal artifact/backup stores.
    if (_matchesHomeSegment(lower, '.ssterm/api_keys') ||
        _matchesHomeSegment(lower, '.ssterm/backups') ||
        _matchesHomeSegment(lower, '.ssterm/agent-output') ||
        _matchesHomeSegment(lower, '.ssterm/agent-notes') ||
        _matchesHomeSegment(lower, '.ssterm/hooks.json') ||
        lower.endsWith('/.ssterm/api_keys.json') ||
        lower.endsWith('/.ssterm/api_keys.enc')) {
      return const SensitivePathVerdict.block(
        'Access to SSTerm credential, hook config, and internal store files is blocked.',
      );
    }

    // System password/shadow databases.
    if (lower == '/etc/shadow' ||
        lower == '/etc/gshadow' ||
        lower == '/etc/master.passwd' ||
        lower.endsWith('/etc/shadow') ||
        lower.endsWith('/etc/gshadow')) {
      return const SensitivePathVerdict.confirm(
        'Reading system shadow password file requires user confirmation.',
      );
    }

    // SSH directory (allow public keys *.pub without confirmation).
    if (_matchesHomeSegment(lower, '.ssh/') ||
        lower == '~/.ssh' ||
        lower.endsWith('/.ssh')) {
      if (basename.endsWith('.pub')) {
        return const SensitivePathVerdict.allow();
      }
      return const SensitivePathVerdict.confirm(
        'Reading SSH keys or SSH configuration (~/.ssh) requires confirmation.',
      );
    }

    // Cloud, container, GPG, package-manager, and git credential stores.
    const sensitiveHomePaths = <({String segment, String label})>[
      (segment: '.aws/', label: 'AWS credentials (~/.aws)'),
      (segment: '.gnupg/', label: 'GPG keyring (~/.gnupg)'),
      (segment: '.netrc', label: 'netrc credentials (~/.netrc)'),
      (segment: '.kube/config', label: 'Kubernetes config (~/.kube/config)'),
      (
        segment: '.docker/config.json',
        label: 'Docker credentials (~/.docker/config.json)',
      ),
      (segment: '.git-credentials', label: 'Git credentials'),
      (segment: '.npmrc', label: 'npm credentials (~/.npmrc)'),
      (segment: '.pypirc', label: 'PyPI credentials (~/.pypirc)'),
      (segment: '.config/gh/hosts.yml', label: 'GitHub CLI tokens'),
      (segment: '.vault-token', label: 'Vault token (~/.vault-token)'),
    ];
    for (final entry in sensitiveHomePaths) {
      if (_matchesHomeSegment(lower, entry.segment)) {
        return SensitivePathVerdict.confirm(
          'Reading ${entry.label} requires user confirmation.',
        );
      }
    }

    // Dotenv files (except benign examples/templates).
    if ((basename == '.env' || basename.startsWith('.env.')) &&
        !_benignEnvTemplates.contains(basename)) {
      return const SensitivePathVerdict.confirm(
        'Reading environment secret file (.env) requires user confirmation.',
      );
    }

    // Standalone private key files anywhere on disk.
    if (_privateKeyFilenames.contains(basename) ||
        (_privateKeyExtensions.any(basename.endsWith) &&
            !basename.endsWith('.pub'))) {
      return const SensitivePathVerdict.confirm(
        'Reading private key or certificate material requires confirmation.',
      );
    }

    return const SensitivePathVerdict.allow();
  }

  /// Hard-blocks writes/edits to SSTerm's own security-critical files (API
  /// keys and hook configurations, including skill-level `hooks.json`) so an
  /// agent cannot self-modify executable hook definitions or steal keys.
  static String? writeBlockReason(String resolvedPath, {String? homeDir}) {
    final normalized = _normalizePath(resolvedPath, homeDir: homeDir);
    final lower = normalized.toLowerCase();
    if (_matchesHomeSegment(lower, '.ssterm/api_keys') ||
        lower.endsWith('/.ssterm/api_keys.json') ||
        lower.endsWith('/.ssterm/api_keys.enc')) {
      return 'Writing to SSTerm API key storage is blocked for security.';
    }
    if (_matchesHomeSegment(lower, '.ssterm/hooks.json') ||
        _skillHooksPathRe.hasMatch(lower)) {
      return 'Modifying Hook configuration files (hooks.json) is blocked for security. Edit hooks in Settings → Hooks instead.';
    }
    return null;
  }

  static final _skillHooksPathRe = RegExp(
    r'/\.(?:ssterm|agents)/skills/[^/]+/(?:hooks/)?hooks\.json$',
    caseSensitive: false,
  );

  /// Returns a prominent warning string when a write/edit targets a high-risk
  /// location (shell startup scripts, SSH auth, system privilege configs,
  /// SSTerm's own config, or a path outside [workspaceRoot]).
  static String? assessWritePath(
    String resolvedPath, {
    String? workspaceRoot,
    String? homeDir,
  }) {
    final normalized = _normalizePath(resolvedPath, homeDir: homeDir);
    final lower = normalized.toLowerCase();
    final basename = _basename(lower);

    if (_matchesHomeSegment(lower, '.ssterm/')) {
      return 'High risk: targets SSTerm configuration or internal data (~/.ssterm).';
    }
    if (_matchesHomeSegment(lower, '.ssh/')) {
      return 'High risk: modifies SSH keys or authorization config (~/.ssh).';
    }
    if (_startupFiles.contains(basename) ||
        _matchesHomeSegment(lower, '.config/fish/config.fish')) {
      return 'High risk: modifies shell startup script ($basename).';
    }
    if (lower == '/etc/sudoers' ||
        lower.startsWith('/etc/sudoers.d/') ||
        lower == '/etc/passwd' ||
        lower == '/etc/shadow' ||
        lower == '/etc/crontab' ||
        lower.startsWith('/etc/cron.') ||
        lower.startsWith('/etc/systemd/system/')) {
      return 'High risk: modifies system privilege, cron, or service definition ($normalized).';
    }

    if (workspaceRoot != null && workspaceRoot.trim().isNotEmpty) {
      final root = _normalizePath(workspaceRoot, homeDir: homeDir);
      final isWithinRoot =
          normalized == root ||
          normalized.startsWith(root.endsWith('/') ? root : '$root/');
      final isTemp =
          lower == '/tmp' ||
          lower.startsWith('/tmp/') ||
          lower.startsWith('/private/tmp/');
      if (!isWithinRoot && !isTemp) {
        return 'Outside current working directory ($root). Verify target path before applying.';
      }
    }
    return null;
  }

  /// Scans a shell command string for explicit references to sensitive paths.
  /// Returns the most severe [SensitivePathVerdict] found across the command.
  static SensitivePathVerdict assessCommand(String command) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return const SensitivePathVerdict.allow();

    if (_sstermInternalRe.hasMatch(trimmed)) {
      return const SensitivePathVerdict.block(
        'Command references SSTerm credential or internal store (~/.ssterm).',
      );
    }

    if (_shadowPathRe.hasMatch(trimmed)) {
      return const SensitivePathVerdict.confirm(
        'Command accesses system shadow password file.',
      );
    }

    if (_sensitiveHomeDirRe.hasMatch(trimmed)) {
      // Allow referencing *.pub public keys when no other sensitive file appears.
      final matches = _sensitiveHomeDirRe.allMatches(trimmed).toList();
      final onlyPubKeys = matches.every(
        (m) => (m.group(0) ?? '').toLowerCase().endsWith('.pub'),
      );
      if (!onlyPubKeys) {
        return const SensitivePathVerdict.confirm(
          'Command accesses sensitive credential directory (~/.ssh, ~/.aws, ~/.gnupg, etc.).',
        );
      }
    }

    final strippedUrls = _stripHttpUrls(trimmed);
    for (final match in _dotenvTokenRe.allMatches(strippedUrls)) {
      final token = (match.group(1) ?? '').toLowerCase();
      if (!_benignEnvTemplates.contains(token)) {
        return SensitivePathVerdict.confirm(
          'Command accesses environment secret file ($token).',
        );
      }
    }

    return const SensitivePathVerdict.allow();
  }

  /// Strips remote `http://` and `https://` URLs before scanning for local
  /// `.env` tokens so probes like `curl https://target/.env` are not mistaken
  /// for reading a local `.env` secret file, while `curl -d @.env https://...`
  /// still matches the local `@.env` argument.
  static String stripHttpUrls(String command) => _stripHttpUrls(command);

  static String _stripHttpUrls(String command) =>
      command.replaceAll(_httpUrlRe, ' ');

  static final _httpUrlRe = RegExp(
    r'''https?://[^\s"'<>|;&]+''',
    caseSensitive: false,
  );

  static final _sstermInternalRe = RegExp(
    r'(?:~|\$HOME|\$\{HOME\}|/root|/home/[^/\s"' "'" r']+|/Users/[^/\s"' "'" r']+|[A-Za-z]:[/\\]Users[/\\][^/\\\s"' "'" r']+)[/\\]\.(?:ssterm[/\\](?:api_keys(?:\.json|\.enc)?|backups|agent-output|agent-notes|hooks\.json)\b|(?:ssterm|agents)[/\\]skills[/\\][^/\s"' "'" r']+[/\\](?:hooks[/\\])?hooks\.json\b)',
    caseSensitive: false,
  );

  static final _shadowPathRe = RegExp(
    r'(?:^|[\s"' "'" r'=<>:])/etc/(?:shadow|gshadow|master\.passwd)(?=$|[\s"' "'" r';|&<>])',
    caseSensitive: false,
  );

  static final _sensitiveHomeDirRe = RegExp(
    r'(?:~|\$HOME|\$\{HOME\}|/root|/home/[^/\s"' "'" r']+|/Users/[^/\s"' "'" r']+|[A-Za-z]:[/\\]Users[/\\][^/\\\s"' "'" r']+)[/\\]\.(?:ssh(?:/[^\s"' "'" r';|&<>]*)?|aws(?:/[^\s"' "'" r';|&<>]*)?|gnupg(?:/[^\s"' "'" r';|&<>]*)?|netrc\b|kube/config\b|docker/config\.json\b|git-credentials\b|npmrc\b|pypirc\b|vault-token\b|config/gh/hosts\.yml\b)',
    caseSensitive: false,
  );

  static final _dotenvTokenRe = RegExp(
    r'(?:^|[\s/"' "'" r'=:<@])(\.env(?:\.[A-Za-z0-9_-]+)?)(?=$|[\s"' "'" r';|&<>])',
    caseSensitive: false,
  );

  static String _normalizePath(String raw, {String? homeDir}) {
    var p = raw.trim().replaceAll('\\', '/');
    if (homeDir != null && homeDir.isNotEmpty) {
      final cleanHome = homeDir.trim().replaceAll('\\', '/').replaceAll(
        RegExp(r'/+$'),
        '',
      );
      if (p == '~') {
        p = cleanHome;
      } else if (p.startsWith('~/')) {
        p = '$cleanHome${p.substring(1)}';
      } else if (p.startsWith(r'$HOME/')) {
        p = '$cleanHome${p.substring(5)}';
      } else if (p.startsWith(r'${HOME}/')) {
        p = '$cleanHome${p.substring(7)}';
      }
    }
    final hasLeadingSlash = p.startsWith('/');
    final parts = <String>[];
    for (final segment in p.split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (parts.isNotEmpty && parts.last != '..') {
          parts.removeLast();
        } else if (!hasLeadingSlash) {
          parts.add('..');
        }
      } else {
        parts.add(segment);
      }
    }
    return hasLeadingSlash ? '/${parts.join('/')}' : parts.join('/');
  }

  static String _basename(String path) {
    final trimmed = path.replaceAll(RegExp(r'/+$'), '');
    final slash = trimmed.lastIndexOf('/');
    return slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
  }

  static bool _matchesHomeSegment(String lowerPath, String segment) {
    final cleanSegment = segment.endsWith('/')
        ? segment.substring(0, segment.length - 1)
        : segment;
    if (lowerPath == '~/$cleanSegment' ||
        lowerPath.startsWith('~/$cleanSegment/')) {
      return true;
    }
    if (lowerPath.contains('/$cleanSegment/') ||
        lowerPath.endsWith('/$cleanSegment')) {
      return true;
    }
    return false;
  }
}
