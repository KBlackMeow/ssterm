/// High-confidence DLP secret redactor for tool outputs and diagnostic logs.
///
/// Targets unmistakable secret formats (PEM private key blocks, known provider
/// API key prefixes, Bearer tokens, and URLs with embedded credentials) so
/// normal troubleshooting output is left untouched while preventing accidental
/// secret exfiltration to third-party LLM providers.
library;

class SecretRedactor {
  SecretRedactor._();

  static final _pemPrivateKeyRe = RegExp(
    r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
  );
  static final _anthropicKeyRe = RegExp(r'\bsk-ant-[A-Za-z0-9_-]{16,}');
  static final _openAiKeyRe = RegExp(
    r'\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}',
  );
  static final _githubTokenRe = RegExp(
    r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})',
  );
  static final _awsKeyRe = RegExp(r'\b(?:AKIA|ASIA)[0-9A-Z]{16}\b');
  static final _googleApiKeyRe = RegExp(r'\bAIza[0-9A-Za-z_-]{35}\b');
  static final _slackTokenRe = RegExp(r'\bxox[baprs]-[0-9A-Za-z-]{10,}\b');
  static final _stripeKeyRe = RegExp(r'\b(?:sk|rk)_live_[0-9A-Za-z]{20,}\b');
  static final _bearerTokenRe = RegExp(
    r'\b(Bearer\s+)[A-Za-z0-9._~+/=-]{20,}',
    caseSensitive: false,
  );
  static final _credentialUrlRe = RegExp(
    r'\b((?:https?|postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqp|ftp)://)[^:\s/@]+:[^@\s/]+@',
    caseSensitive: false,
  );

  /// Replaces high-confidence secrets in [text] with typed redaction markers.
  static String redact(String text) {
    if (text.isEmpty) return text;
    var out = text;
    out = out.replaceAll(_pemPrivateKeyRe, '[REDACTED:PRIVATE_KEY]');
    out = out.replaceAll(_anthropicKeyRe, '[REDACTED:ANTHROPIC_KEY]');
    out = out.replaceAll(_openAiKeyRe, '[REDACTED:OPENAI_KEY]');
    out = out.replaceAll(_githubTokenRe, '[REDACTED:GITHUB_TOKEN]');
    out = out.replaceAll(_awsKeyRe, '[REDACTED:AWS_KEY]');
    out = out.replaceAll(_googleApiKeyRe, '[REDACTED:GOOGLE_KEY]');
    out = out.replaceAll(_slackTokenRe, '[REDACTED:SLACK_TOKEN]');
    out = out.replaceAll(_stripeKeyRe, '[REDACTED:STRIPE_KEY]');
    out = out.replaceAllMapped(
      _bearerTokenRe,
      (m) => '${m.group(1)}[REDACTED:TOKEN]',
    );
    out = out.replaceAllMapped(
      _credentialUrlRe,
      (m) => '${m.group(1)}[REDACTED:CREDENTIALS]@',
    );
    return out;
  }
}
