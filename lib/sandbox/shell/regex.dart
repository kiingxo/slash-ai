/// Translation of POSIX regular expressions (BRE/ERE) to Dart [RegExp].
library;

/// The regex dialect a command was asked to use.
enum RegexFlavor {
  /// POSIX basic: `\(`, `\{`, `\|`, `\+` are operators; bare ones are literal.
  basic,

  /// POSIX extended (`grep -E`, `sed -E`).
  extended,

  /// Perl-like; passed to Dart as-is (`grep -P`, `rg`).
  perl,

  /// A literal string (`grep -F`).
  fixed,
}

/// Body of a bracket expression for a POSIX class name like `alpha`.
String posixClass(String name) => switch (name) {
  'alpha' => 'a-zA-Z',
  'digit' => '0-9',
  'alnum' => 'a-zA-Z0-9',
  'upper' => 'A-Z',
  'lower' => 'a-z',
  'space' => r'\s',
  'blank' => r' \t',
  'punct' => r'!-\/:-@\[-`{-~',
  'xdigit' => '0-9A-Fa-f',
  'word' => 'A-Za-z0-9_',
  'cntrl' => r'\x00-\x1f\x7f',
  'print' => r'\x20-\x7e',
  'graph' => r'\x21-\x7e',
  _ => throw FormatException('invalid character class [:$name:]'),
};

/// Converts a POSIX regex to Dart syntax.
String translatePosix(String p, {required bool extended}) {
  final b = StringBuffer();
  var atStart = true;
  var interval = false;
  for (var i = 0; i < p.length; i++) {
    final c = p[i];
    final wasStart = atStart;
    atStart = false;
    if (c == r'\' && i + 1 < p.length) {
      final n = p[++i];
      if (!extended && '(){}|+?'.contains(n)) {
        b.write(n);
        if (n == '(' || n == '|') atStart = true;
        continue;
      }
      if (n == '<' || n == '>') {
        b.write(r'\b');
      } else if ('wWsSbBdD'.contains(n) || RegExp(r'\d').hasMatch(n)) {
        b.write('\\$n');
      } else if (n == 'n') {
        b.write(r'\n');
      } else if (n == 't') {
        b.write(r'\t');
      } else {
        b.write(RegExp.escape(n));
      }
      continue;
    }
    switch (c) {
      case '[':
        i = _bracket(p, i, b);
      case '*' when wasStart:
        b.write(r'\*');
      case '(' || ')' || '{' || '}' || '|' || '+' || '?' when !extended:
        b.write('\\$c');
      case '(' || '|':
        b.write(c);
        atStart = true;
      case '{' when RegExp(r'^\{\d+(,\d*)?\}').hasMatch(p.substring(i)):
        b.write('{');
        interval = true;
      case '{':
        b.write(r'\{');
      case '}' when interval:
        b.write('}');
        interval = false;
      case '}':
        b.write(r'\}');
      case '^':
        b.write('^');
        atStart = true;
      default:
        b.write(c);
    }
  }
  return b.toString();
}

/// Translates the bracket expression at [start] into [b]; returns its end.
int _bracket(String p, int start, StringBuffer b) {
  var j = start + 1;
  final out = StringBuffer('[');
  if (j < p.length && p[j] == '^') {
    out.write('^');
    j++;
  }
  if (j < p.length && p[j] == ']') {
    out.write(r'\]');
    j++;
  }
  while (j < p.length && p[j] != ']') {
    if (p.startsWith('[:', j)) {
      final end = p.indexOf(':]', j + 2);
      if (end > 0) {
        out.write(posixClass(p.substring(j + 2, end)));
        j = end + 2;
        continue;
      }
    }
    final c = p[j];
    out.write(c == r'\' || c == '[' ? '\\$c' : c);
    j++;
  }
  if (j >= p.length) {
    b.write(r'\[');
    return start;
  }
  out.write(']');
  b.write(out);
  return j;
}

/// Converts one pattern of [flavor] to Dart regex source.
String regexSource(String pattern, RegexFlavor flavor) => switch (flavor) {
  RegexFlavor.fixed => RegExp.escape(pattern),
  RegexFlavor.perl => pattern,
  RegexFlavor.basic => translatePosix(pattern, extended: false),
  RegexFlavor.extended => translatePosix(pattern, extended: true),
};

/// Compiles [patterns] (any of which may match) into one [RegExp].
RegExp compilePatterns(
  List<String> patterns, {
  RegexFlavor flavor = RegexFlavor.basic,
  bool ignoreCase = false,
  bool word = false,
  bool line = false,
}) {
  final sources = [for (final p in patterns) regexSource(p, flavor)];
  var src = sources.length == 1 ? sources.first : sources.map((s) => '(?:$s)').join('|');
  if (sources.isEmpty) src = r'(?!)';
  if (word) src = '(?<![A-Za-z0-9_])(?:$src)(?![A-Za-z0-9_])';
  if (line) src = '^(?:$src)\$';
  return RegExp(src, caseSensitive: !ignoreCase);
}
