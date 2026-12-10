/// Pure helpers behind the ops screens: validation, runbook parsing, log
/// heuristics and terminal key sequences. Free of Flutter so they can be
/// unit-tested directly.
library;

// ---------------------------------------------------------------------------
// Server form validation
// ---------------------------------------------------------------------------

final _hostPattern = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9.\-]*[A-Za-z0-9])?$');
final _ipv6Pattern = RegExp(r'^\[?[0-9A-Fa-f:]+\]?$');
final _userPattern = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.\-]*\$?$');

abstract final class ServerFormRules {
  static String? name(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return 'Give the server a name';
    if (s.length > 40) return 'Keep it under 40 characters';
    return null;
  }

  static String? host(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return 'Enter a hostname or IP address';
    if (s.contains('://')) return 'Just the host — no protocol';
    if (s.contains('@')) return 'Put the username in its own field';
    if (s.contains(' ')) return 'Hosts cannot contain spaces';
    if (!_hostPattern.hasMatch(s) && !(s.contains(':') && _ipv6Pattern.hasMatch(s))) {
      return 'That does not look like a hostname or IP';
    }
    return null;
  }

  static String? port(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return 'Required';
    final n = int.tryParse(s);
    if (n == null || n < 1 || n > 65535) return '1–65535';
    return null;
  }

  static String? username(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return 'Enter the SSH user';
    if (!_userPattern.hasMatch(s)) return 'Letters, digits, dot, dash or underscore';
    return null;
  }

  /// [required] is false when editing a server that already has a saved key
  /// (blank keeps it).
  static String? privateKey(String? v, {required bool required}) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return required ? 'Paste the private key (PEM / OpenSSH format)' : null;
    if (!s.contains('-----BEGIN') || !s.contains('PRIVATE KEY-----')) {
      return 'Expected a key starting with -----BEGIN … PRIVATE KEY-----';
    }
    if (s.contains('PUBLIC KEY')) return 'That is a public key — paste the private one';
    return null;
  }

  static String? password(String? v, {required bool required}) {
    if ((v ?? '').isEmpty && required) return 'Enter the password';
    return null;
  }
}

/// "web, prod , eu-west" → ['web', 'prod', 'eu-west'] (deduplicated, lowercased).
List<String> parseTags(String raw) {
  final seen = <String>{};
  return [
    for (final t in raw.split(RegExp(r'[,\s]+')))
      if (t.trim().isNotEmpty && seen.add(t.trim().toLowerCase())) t.trim().toLowerCase(),
  ];
}

// ---------------------------------------------------------------------------
// Runbooks
// ---------------------------------------------------------------------------

/// One command per line; blank lines and `#` comments are dropped.
List<String> parseSteps(String text) => [
  for (final line in text.split('\n'))
    if (line.trim().isNotEmpty && !line.trimLeft().startsWith('#')) line.trim(),
];

String stepsToText(List<String> steps) => steps.join('\n');

enum StepStatus { pending, running, ok, failed, skipped }

/// What happens to the remaining steps once [index] finished with [ok].
/// Returns true when the run should stop.
bool shouldStopAfter({required bool ok, required bool stopOnError}) => !ok && stopOnError;

// ---------------------------------------------------------------------------
// Logs
// ---------------------------------------------------------------------------

enum LogLevel { error, warn, info, debug, plain }

final _errorPattern = RegExp(
  r'\b(ERROR|ERR|FATAL|CRIT(ICAL)?|PANIC|EMERG|ALERT|SEVERE|Traceback|Exception|exception|failed|Failed|FAILED)\b|level=(error|fatal|panic)|"level":\s*"(error|fatal|panic)"',
);
final _warnPattern = RegExp(
  r'\b(WARN(ING)?|Warn(ing)?|DEPRECAT\w*|deprecated)\b|level=warn(ing)?|"level":\s*"warn(ing)?"',
);
final _infoPattern = RegExp(r'\b(INFO|Info|NOTICE)\b|level=info|"level":\s*"info"');
final _debugPattern = RegExp(r'\b(DEBUG|Debug|TRACE|Trace|VERBOSE)\b|level=(debug|trace)|"level":\s*"(debug|trace)"');

/// Heuristic level detection that works across common log formats
/// (bracketed levels, logfmt, JSON, Python tracebacks, journald).
LogLevel detectLogLevel(String line) {
  if (_errorPattern.hasMatch(line)) return LogLevel.error;
  if (_warnPattern.hasMatch(line)) return LogLevel.warn;
  if (_debugPattern.hasMatch(line)) return LogLevel.debug;
  if (_infoPattern.hasMatch(line)) return LogLevel.info;
  return LogLevel.plain;
}

final _ansi = RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*\x07|[@-Z\\-_])');

String stripAnsi(String s) => _ansi.hasMatch(s) ? s.replaceAll(_ansi, '') : s;

/// Re-assembles a byte-chunked stream into whole lines.
class LineAssembler {
  final _partial = StringBuffer();

  /// Returns the complete lines contained in [chunk]; keeps any trailing
  /// partial line for the next call.
  List<String> push(String chunk) {
    final parts = chunk.split('\n');
    final out = <String>[];
    for (var i = 0; i < parts.length; i++) {
      if (i == parts.length - 1) {
        _partial.write(parts[i]);
      } else {
        _partial.write(parts[i]);
        out.add(_clean(_partial.toString()));
        _partial.clear();
      }
    }
    return out;
  }

  /// Emits the trailing partial line, if any.
  String? flush() {
    if (_partial.isEmpty) return null;
    final s = _clean(_partial.toString());
    _partial.clear();
    return s;
  }

  static String _clean(String s) => stripAnsi(s.endsWith('\r') ? s.substring(0, s.length - 1) : s);
}

/// Appends [lines] to [buffer], dropping the oldest beyond [cap]. Returns how
/// many lines were dropped.
int appendCapped(List<String> buffer, Iterable<String> lines, {int cap = 5000}) {
  buffer.addAll(lines);
  final over = buffer.length - cap;
  if (over > 0) buffer.removeRange(0, over);
  return over > 0 ? over : 0;
}

/// Case-insensitive match ranges of [query] in [line] as (start, end) pairs.
List<(int, int)> findMatches(String line, String query) {
  if (query.isEmpty) return const [];
  final hay = line.toLowerCase();
  final needle = query.toLowerCase();
  final out = <(int, int)>[];
  var from = 0;
  while (true) {
    final i = hay.indexOf(needle, from);
    if (i < 0) break;
    out.add((i, i + needle.length));
    from = i + needle.length;
  }
  return out;
}

/// Prompt asking the model to diagnose a log excerpt.
String explainLogsPrompt({
  required String server,
  required String kind,
  required String name,
  required List<String> lines,
}) =>
    '''
These are the last ${lines.length} log lines of the $kind "$name" on server "$server".

```
${lines.join('\n')}
```

What is going wrong (if anything)? Point at the specific lines that matter, explain the likely root cause, and list concrete next steps (commands to run, config to check). If the logs look healthy, say so briefly.''';

// ---------------------------------------------------------------------------
// Terminal extra keys
// ---------------------------------------------------------------------------

enum ExtraKey {
  esc('Esc'),
  tab('Tab'),
  ctrl('Ctrl'),
  up('↑'),
  down('↓'),
  left('←'),
  right('→'),
  pipe('|'),
  tilde('~'),
  slash('/'),
  dash('-'),
  home('Home'),
  end('End');

  const ExtraKey(this.label);
  final String label;

  bool get isModifier => this == ExtraKey.ctrl;
}

/// The bytes to send for [key]. Arrows honour DECCKM (application cursor
/// mode, used by vim/less) when [appCursor] is set. Returns null for
/// modifiers.
String? extraKeySequence(ExtraKey key, {bool appCursor = false}) {
  final csi = appCursor ? '\x1bO' : '\x1b[';
  return switch (key) {
    ExtraKey.esc => '\x1b',
    ExtraKey.tab => '\t',
    ExtraKey.ctrl => null,
    ExtraKey.up => '${csi}A',
    ExtraKey.down => '${csi}B',
    ExtraKey.right => '${csi}C',
    ExtraKey.left => '${csi}D',
    ExtraKey.home => '${csi}H',
    ExtraKey.end => '${csi}F',
    ExtraKey.pipe => '|',
    ExtraKey.tilde => '~',
    ExtraKey.slash => '/',
    ExtraKey.dash => '-',
  };
}

/// Applies a Ctrl modifier to typed [data]: letters map to C0 control codes
/// (Ctrl+C → 0x03), `@[\]^_` and space follow the usual VT mapping. Anything
/// else is returned unchanged.
String applyCtrl(String data) {
  if (data.length != 1) return data;
  final c = data.codeUnitAt(0);
  if (c >= 0x61 && c <= 0x7a) return String.fromCharCode(c - 0x60); // a–z
  if (c >= 0x40 && c <= 0x5f) return String.fromCharCode(c - 0x40); // @, A–Z, [\]^_
  if (c == 0x20) return '\x00'; // Ctrl+Space
  if (c == 0x3f) return '\x7f'; // Ctrl+? → DEL
  return data;
}

/// Formats [commands] as a prompt-prefixed block for confirmation dialogs.
String describeCommands(List<String> commands) => commands.map((c) => '  \$ $c').join('\n');
