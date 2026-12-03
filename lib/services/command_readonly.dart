/// Host-side proof that a shell command cannot change files or system state.
///
/// The model labels its own commands `normal`, `warning` or `dangerous`, and
/// the host only had a short deny-list to raise that label. A model that
/// mislabelled `mv`, `sed -i`, `tee` or `echo x > /etc/conf` as `normal` ran
/// unattended. This check works the other way round: a command is read-only
/// only if EVERY part of it is on an allow-list with safe arguments. Anything
/// the parser cannot prove (redirection, command substitution, unknown
/// programs, risky flags) is "not provably read-only", which the caller
/// treats as a warning. Being wrong in that direction costs one confirmation;
/// being wrong in the other costs a changed production file.
library;

class CommandReadOnly {
  const CommandReadOnly._();

  static bool isReadOnly(String command) {
    final segments = _segments(command);
    if (segments == null || segments.isEmpty) return false;
    return segments.every(_segmentIsReadOnly);
  }

  // ── Tokenizer ──────────────────────────────────────────────────────────

  /// Splits [command] into simple commands separated by `;`, `|`, `&&`, `||`
  /// or newlines, each a list of unquoted words. Returns null for syntax the
  /// parser refuses to reason about.
  static List<List<String>>? _segments(String command) {
    final segments = <List<String>>[];
    var words = <String>[];
    final word = StringBuffer();
    var hasWord = false;
    String? quote;

    void endWord() {
      if (hasWord) words.add(word.toString());
      word.clear();
      hasWord = false;
    }

    bool endSegment() {
      endWord();
      if (words.isEmpty) return false;
      segments.add(words);
      words = <String>[];
      return true;
    }

    for (var i = 0; i < command.length; i++) {
      final c = command[i];
      final next = i + 1 < command.length ? command[i + 1] : '';
      if (quote == "'") {
        if (c == "'") {
          quote = null;
        } else {
          word.write(c);
        }
        continue;
      }
      if (quote == '"') {
        if (c == '"') {
          quote = null;
        } else if (c == '`' || (c == r'$' && next == '(')) {
          return null;
        } else if (c == r'\' && next.isNotEmpty) {
          word.write(next);
          i++;
        } else {
          word.write(c);
        }
        continue;
      }
      switch (c) {
        case "'" || '"':
          quote = c;
          hasWord = true;
        case r'\':
          if (next.isEmpty) return null;
          if (next == '\n') {
            i++; // line continuation
          } else {
            word.write(next);
            hasWord = true;
            i++;
          }
        case '`' || '(' || ')' || '{' || '}':
          return null;
        case r'$':
          if (next == '(' || next == '{') return null;
          word.write(c);
          hasWord = true;
        case ' ' || '\t' || '\r':
          endWord();
        case '\n' || ';':
          if (!endSegment()) return null;
        case '|':
          if (!endSegment()) return null;
          if (next == '|') i++;
        case '&':
          if (next == '&') {
            if (!endSegment()) return null;
            i++;
          } else if (word.toString().endsWith('>') ||
              (word.isEmpty && next == '>')) {
            word.write(c); // part of `2>&1` / `&>/dev/null`
            hasWord = true;
          } else {
            return null; // background job
          }
        case '>' || '<':
          word.write(c);
          hasWord = true;
        default:
          word.write(c);
          hasWord = true;
      }
    }
    if (quote != null) return null;
    endWord();
    if (words.isNotEmpty) segments.add(words);
    return segments;
  }

  // ── Per-command rules ──────────────────────────────────────────────────

  static bool _segmentIsReadOnly(List<String> words) {
    final redirected = _stripSafeRedirects(words);
    if (redirected == null || redirected.isEmpty) return false;
    final name = redirected.first;
    if (name.contains('=') && !name.startsWith('-')) return false; // VAR=x cmd
    final args = redirected.sublist(1);
    final rule = _rules[name];
    if (rule == null) return false;
    return rule(args);
  }

  /// Removes `2>&1`, `>/dev/null`, `2>/dev/null`, `&>/dev/null` and `< file`.
  /// Any other redirection returns null.
  static List<String>? _stripSafeRedirects(List<String> words) {
    final out = <String>[];
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      if (w == '2>&1' || w == '1>&2' || w == '>&2') continue;
      if (w == '>/dev/null' ||
          w == '2>/dev/null' ||
          w == '1>/dev/null' ||
          w == '&>/dev/null') {
        continue;
      }
      if ((w == '>' || w == '2>' || w == '1>' || w == '&>') &&
          i + 1 < words.length &&
          words[i + 1] == '/dev/null') {
        i++;
        continue;
      }
      if (w == '<' && i + 1 < words.length) {
        i++;
        continue;
      }
      if (w.contains('>') || w.contains('<')) return null;
      out.add(w);
    }
    return out;
  }

  static bool _noFlags(List<String> args, Set<String> banned) => !args.any(
    (a) =>
        banned.contains(a) ||
        banned.any((b) => b.startsWith('--') && a.startsWith('$b=')),
  );

  static List<String> _positionals(List<String> args) =>
      args.where((a) => !a.startsWith('-')).toList();

  static bool _any(List<String> _) => true;

  static final Map<String, bool Function(List<String>)> _rules = {
    for (final n in const [
      'pwd',
      'cd',
      'ls',
      'cat',
      'head',
      'tail',
      'wc',
      'grep',
      'egrep',
      'fgrep',
      'cut',
      'tr',
      'echo',
      'printf',
      'test',
      '[',
      'true',
      'false',
      'basename',
      'dirname',
      'realpath',
      'readlink',
      'which',
      'type',
      'whoami',
      'id',
      'uname',
      'uptime',
      'df',
      'du',
      'free',
      'ps',
      'pgrep',
      'lsof',
      'netstat',
      'stat',
      'nl',
      'tac',
      'rev',
      'fold',
      'column',
      'diff',
      'cmp',
      'md5sum',
      'sha1sum',
      'sha256sum',
      'sha512sum',
      'cksum',
      'lscpu',
      'lsblk',
      'lsmod',
      'vmstat',
      'iostat',
      'w',
      'who',
      'last',
      'nproc',
      'seq',
      'sleep',
      'expr',
      'arch',
      'getconf',
      'od',
      'hexdump',
      'strings',
      'jq',
    ])
      n: _any,
    'rg': (a) => _noFlags(a, {'--pre', '--pre-glob'}),
    'sort': (a) => !a.any(
      (x) =>
          x == '-o' ||
          x.startsWith('--output') ||
          RegExp(r'^-[A-Za-z]*o').hasMatch(x),
    ),
    'uniq': (a) => _positionals(a).length <= 1,
    'date': (a) => !a.any(
      (x) => x.startsWith('--set') || RegExp(r'^-[A-Za-z]*s').hasMatch(x),
    ),
    'hostname': (a) => _positionals(a).isEmpty,
    'file': (a) => !a.contains('-C') && !a.contains('--compile'),
    'ss': (a) => !a.any((x) => x == '-K' || x == '--kill'),
    'top': (a) => a.any((x) => RegExp(r'^-[A-Za-z]*b').hasMatch(x)),
    'find': (a) => !a.any(
      (x) => const {
        '-exec',
        '-execdir',
        '-ok',
        '-okdir',
        '-delete',
        '-fprint',
        '-fprint0',
        '-fprintf',
        '-fls',
      }.contains(x),
    ),
    'sed': _sedReadOnly,
    'awk': _awkReadOnly,
    'git': _gitReadOnly,
    'systemctl': (a) {
      final p = _positionals(a);
      return p.isNotEmpty &&
          const {
            'status',
            'is-active',
            'is-enabled',
            'is-failed',
            'list-units',
            'list-unit-files',
            'list-timers',
            'show',
            'cat',
          }.contains(p.first);
    },
    'journalctl': (a) => !a.any(
      (x) =>
          x.startsWith('--vacuum') ||
          x == '--rotate' ||
          x == '--flush' ||
          x == '--sync' ||
          x.startsWith('--setup-keys'),
    ),
    'docker': (a) {
      final p = _positionals(a);
      return p.isNotEmpty &&
          const {
            'ps',
            'images',
            'logs',
            'inspect',
            'stats',
            'version',
            'info',
            'top',
            'port',
            'diff',
            'history',
          }.contains(p.first);
    },
    'kubectl': (a) {
      final p = _positionals(a);
      return p.isNotEmpty &&
          const {
            'get',
            'describe',
            'logs',
            'top',
            'version',
            'explain',
          }.contains(p.first);
    },
  };

  static bool _sedReadOnly(List<String> a) {
    // Only line-range / pattern printing: sed -n '5,10p' file, sed -n '/x/p'.
    if (a.isEmpty || a.first != '-n') return false;
    final rest = a.sublist(1);
    if (rest.length < 2) return false;
    final script = rest.first;
    return RegExp(r'^(\d+(,\d+|,\$)?|\$|/[^/]*/)p$').hasMatch(script) &&
        !rest.skip(1).any((x) => x.startsWith('-'));
  }

  static bool _awkReadOnly(List<String> a) {
    final p = _positionals(a);
    if (p.isEmpty) return false;
    final script = p.first;
    return !RegExp(r'system|getline|close|ENVIRON|[>|]').hasMatch(script) &&
        !a.any((x) => x == '-f' || x.startsWith('--source') || x == '-i');
  }

  static bool _gitReadOnly(List<String> a) {
    final p = _positionals(a);
    if (p.isEmpty) return false;
    const ok = {
      'status',
      'log',
      'diff',
      'show',
      'blame',
      'describe',
      'rev-parse',
      'ls-files',
      'ls-tree',
      'shortlog',
      'grep',
      'remote',
      'config',
    };
    if (!ok.contains(p.first)) return false;
    if (a.any((x) => x.startsWith('--output') || x == '-o')) return false;
    if (p.first == 'remote') return p.length == 1 || p[1] == '-v';
    if (p.first == 'config') {
      return a.contains('--get') || a.contains('--list') || a.contains('-l');
    }
    return true;
  }
}
