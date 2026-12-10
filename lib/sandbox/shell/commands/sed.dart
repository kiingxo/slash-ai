/// `sed`: a stream editor supporting the commonly used GNU subset.
library;

import '../context.dart';
import '../regex.dart';
import 'common.dart';

/// The `sed` builtin.
Map<String, ShellCommand> sedCommands() => {'sed': _sed};

sealed class _Addr {
  const _Addr();
}

final class _Line extends _Addr {
  const _Line(this.n);
  final int n;
}

final class _Last extends _Addr {
  const _Last();
}

final class _Re extends _Addr {
  const _Re(this.re);
  final RegExp re;
}

final class _Plus extends _Addr {
  const _Plus(this.n);
  final int n;
}

final class _Step extends _Addr {
  const _Step(this.first, this.step);
  final int first;
  final int step;
}

class _Cmd {
  _Cmd(this.name);
  final String name;
  _Addr? a1;
  _Addr? a2;
  bool negate = false;

  // s and y
  RegExp? re;
  String replacement = '';
  bool global = false;
  int nth = 1;
  bool printAfter = false;
  Map<int, int>? ymap;

  /// Text for a, i, c; label-free exit code for q/Q.
  String text = '';
  int exitCode = 0;
  List<_Cmd> block = const [];

  // range state
  bool active = false;
  int rangeEnd = 0;
}

class _SedParser {
  _SedParser(this.src, this.flavor);
  final String src;
  final RegexFlavor flavor;
  int i = 0;
  RegExp? lastRe;

  bool get atEnd => i >= src.length;
  String get peek => src[i];

  Never fail(String msg) => throw CommandError('-e expression #1, char ${i + 1}: $msg');

  void skipSpace() {
    while (!atEnd && (peek == ' ' || peek == '\t')) {
      i++;
    }
  }

  List<_Cmd> parse({bool inBlock = false}) {
    final cmds = <_Cmd>[];
    while (true) {
      while (!atEnd && (' \t\n;'.contains(peek))) {
        i++;
      }
      if (atEnd) {
        if (inBlock) fail("unmatched `{'");
        return cmds;
      }
      if (peek == '}') {
        if (!inBlock) fail("unexpected `}'");
        i++;
        return cmds;
      }
      if (peek == '#') {
        while (!atEnd && peek != '\n') {
          i++;
        }
        continue;
      }
      cmds.add(command());
    }
  }

  _Cmd command() {
    final a1 = address();
    _Addr? a2;
    if (a1 != null) {
      skipSpace();
      if (!atEnd && peek == ',') {
        i++;
        skipSpace();
        if (!atEnd && peek == '+') {
          i++;
          a2 = _Plus(number());
        } else {
          a2 = address() ?? fail('unexpected `,\'');
        }
      }
    }
    skipSpace();
    var negate = false;
    while (!atEnd && peek == '!') {
      negate = true;
      i++;
      skipSpace();
    }
    if (atEnd) fail('missing command');
    final name = src[i++];
    final c = _Cmd(name)
      ..a1 = a1
      ..a2 = a2
      ..negate = negate;
    switch (name) {
      case '{':
        c.block = parse(inBlock: true);
        return c;
      case 's':
        substitute(c);
      case 'y':
        transliterate(c);
      case 'a' || 'i' || 'c':
        c.text = textArg();
        return c;
      case 'q' || 'Q':
        skipSpace();
        if (!atEnd && RegExp(r'\d').hasMatch(peek)) c.exitCode = number();
      case 'p' || 'P' || 'd' || 'D' || '=' || 'n' || 'N' || 'h' || 'H' || 'g' || 'G' || 'x' || 'l':
        break;
      case 'r' || 'w' || 'R' || 'W' || 'e' || 'b' || 't' || 'T' || ':':
        fail("command `$name' is not supported in the sandbox");
      default:
        fail("unknown command: `$name'");
    }
    skipSpace();
    if (!atEnd && !';\n}#'.contains(peek)) fail('extra characters after command');
    return c;
  }

  int number() {
    final start = i;
    while (!atEnd && RegExp(r'\d').hasMatch(peek)) {
      i++;
    }
    if (start == i) fail('expected number');
    return int.parse(src.substring(start, i));
  }

  _Addr? address() {
    if (atEnd) return null;
    final c = peek;
    if (RegExp(r'\d').hasMatch(c)) {
      final n = number();
      if (!atEnd && peek == '~') {
        i++;
        return _Step(n, number());
      }
      return _Line(n);
    }
    if (c == r'$') {
      i++;
      return const _Last();
    }
    if (c == '/' || c == r'\') {
      if (c == r'\') i++;
      final delim = src[i++];
      final pattern = delimited(delim);
      var ignoreCase = false;
      while (!atEnd && (peek == 'I' || peek == 'M')) {
        ignoreCase |= peek == 'I';
        i++;
      }
      return _Re(regex(pattern, ignoreCase));
    }
    return null;
  }

  RegExp regex(String pattern, bool ignoreCase) {
    if (pattern.isEmpty) {
      return lastRe ?? fail('no previous regular expression');
    }
    final re = RegExp(regexSource(pattern, flavor), caseSensitive: !ignoreCase);
    lastRe = re;
    return re;
  }

  /// Reads up to an unescaped [delim]; `\delim` becomes the delimiter itself.
  String delimited(String delim) {
    final b = StringBuffer();
    while (true) {
      if (atEnd) fail('unterminated address regex');
      final c = src[i];
      if (c == r'\' && i + 1 < src.length) {
        final n = src[i + 1];
        if (n == delim) {
          b.write(delim == '&' ? r'\&' : n);
        } else if (n == 'n') {
          b.write(r'\n');
        } else {
          b
            ..write(c)
            ..write(n);
        }
        i += 2;
        continue;
      }
      if (c == '[' && delim != '[') {
        // Copy a bracket expression whole; the delimiter is literal inside it.
        final start = i;
        var j = i + 1;
        if (j < src.length && src[j] == '^') j++;
        if (j < src.length && src[j] == ']') j++;
        while (j < src.length && src[j] != ']') {
          j++;
        }
        if (j < src.length) {
          b.write(src.substring(start, j + 1));
          i = j + 1;
          continue;
        }
      }
      if (c == delim) {
        i++;
        return b.toString();
      }
      if (c == '\n' && delim != '\n') fail("unterminated `s' command");
      b.write(c);
      i++;
    }
  }

  void substitute(_Cmd c) {
    if (atEnd) fail("unterminated `s' command");
    final delim = src[i++];
    final pattern = delimited(delim);
    final rep = StringBuffer();
    while (true) {
      if (atEnd) fail("unterminated `s' command");
      final ch = src[i];
      if (ch == r'\' && i + 1 < src.length) {
        final n = src[i + 1];
        rep.write(n == delim && delim != '&' ? n : '$ch$n');
        i += 2;
        continue;
      }
      if (ch == delim) {
        i++;
        break;
      }
      rep.write(ch);
      i++;
    }
    var ignoreCase = false;
    while (!atEnd && RegExp(r'[gpiIme0-9]').hasMatch(peek)) {
      final f = src[i];
      if (f == 'g') c.global = true;
      if (f == 'p') c.printAfter = true;
      if (f == 'i' || f == 'I') ignoreCase = true;
      if (RegExp(r'\d').hasMatch(f)) {
        c.nth = number();
        continue;
      }
      i++;
    }
    c
      ..re = regex(pattern, ignoreCase)
      ..replacement = rep.toString();
  }

  void transliterate(_Cmd c) {
    final delim = src[i++];
    final a = _unescape(delimited(delim));
    final b = _unescape(delimited(delim));
    if (a.length != b.length) fail("strings for `y' command are different lengths");
    c.ymap = {for (var k = 0; k < a.length; k++) a.codeUnitAt(k): b.codeUnitAt(k)};
  }

  String _unescape(String s) => s.replaceAllMapped(
    RegExp(r'\\(.)'),
    (m) => switch (m[1]) {
      'n' => '\n',
      't' => '\t',
      _ => m[1]!,
    },
  );

  /// Text of a/i/c: GNU one-liner (`a text`) or classic (`a\` newline text).
  String textArg() {
    skipSpace();
    if (!atEnd && peek == r'\') {
      i++;
      if (!atEnd && peek == '\n') i++;
      skipSpace();
    }
    final b = StringBuffer();
    while (!atEnd && peek != '\n') {
      if (peek == r'\' && i + 1 < src.length) {
        final n = src[i + 1];
        if (n == '\n') {
          b.write('\n');
        } else if (n == 't') {
          b.write('\t');
        } else {
          b.write(n);
        }
        i += 2;
        continue;
      }
      b.write(peek);
      i++;
    }
    return b.toString();
  }
}

class _QuitSignal implements Exception {
  const _QuitSignal(this.code, {required this.print});
  final int code;
  final bool print;
}

/// Executes a parsed script over a list of lines.
class _SedRun {
  _SedRun(this.cmds, this.lines, {required this.quiet});
  final List<_Cmd> cmds;
  final List<String> lines;
  final bool quiet;
  final out = StringBuffer();
  int idx = 0;
  String ps = '';
  String hold = '';
  final appendQueue = <String>[];

  int get lineNo => idx + 1;
  bool get isLast => idx >= lines.length - 1;

  bool _matchOne(_Addr a) => switch (a) {
    _Line(:final n) => lineNo == n,
    _Last() => isLast,
    _Re(:final re) => re.hasMatch(ps),
    _Step(:final first, :final step) => step <= 0 ? lineNo == first : lineNo >= first && (lineNo - first) % step == 0,
    _Plus() => false,
  };

  bool _selected(_Cmd c) {
    final a1 = c.a1;
    final a2 = c.a2;
    bool r;
    if (a1 == null) {
      r = true;
    } else if (a2 == null) {
      r = _matchOne(a1);
    } else if (!c.active) {
      r = _matchOne(a1);
      if (r) {
        c.active = true;
        switch (a2) {
          case _Line(:final n) when n <= lineNo:
            c.active = false;
          case _Plus(:final n):
            c.rangeEnd = lineNo + n;
            if (n == 0) c.active = false;
          case _Last() when isLast:
            c.active = false;
          default:
            break;
        }
      }
    } else {
      r = true;
      switch (a2) {
        case _Line(:final n):
          if (lineNo >= n) c.active = false;
          if (lineNo > n) r = false;
        case _Plus():
          if (lineNo >= c.rangeEnd) c.active = false;
        case _Last():
          if (isLast) c.active = false;
        case _Re(:final re):
          if (re.hasMatch(ps)) c.active = false;
        case _Step():
          c.active = false;
      }
    }
    return r != c.negate;
  }

  void _emit(String s) => out
    ..write(s)
    ..write('\n');

  /// Runs the script over every line. Returns the exit code.
  int run() {
    try {
      while (idx < lines.length) {
        ps = lines[idx];
        final deleted = !_exec(cmds);
        if (!deleted && !quiet) _emit(ps);
        _flushAppends();
        idx++;
      }
    } on _QuitSignal catch (q) {
      if (q.print && !quiet) _emit(ps);
      _flushAppends();
      return q.code;
    }
    return 0;
  }

  void _flushAppends() {
    for (final a in appendQueue) {
      _emit(a);
    }
    appendQueue.clear();
  }

  /// Executes [list]; returns false when the pattern space was deleted.
  bool _exec(List<_Cmd> list) {
    for (final c in list) {
      if (!_selected(c)) continue;
      switch (c.name) {
        case '{':
          if (!_exec(c.block)) return false;
        case 's':
          final (result, changed) = _substitute(c, ps);
          ps = result;
          if (changed && c.printAfter) _emit(ps);
        case 'y':
          ps = String.fromCharCodes(ps.codeUnits.map((u) => c.ymap![u] ?? u));
        case 'p':
          _emit(ps);
        case 'P':
          _emit(ps.split('\n').first);
        case 'd':
          return false;
        case 'D':
          final nl = ps.indexOf('\n');
          if (nl < 0) return false;
          ps = ps.substring(nl + 1);
          return _exec(cmds);
        case '=':
          _emit('$lineNo');
        case 'l':
          _emit('${ps.replaceAll(r'\', r'\\').replaceAll('\t', r'\t')}\$');
        case 'a':
          appendQueue.add(c.text);
        case 'i':
          _emit(c.text);
        case 'c':
          if (c.a2 == null || !c.active || c.negate) _emit(c.text);
          return false;
        case 'q':
          throw _QuitSignal(c.exitCode, print: true);
        case 'Q':
          throw _QuitSignal(c.exitCode, print: false);
        case 'n':
          if (idx + 1 >= lines.length) throw const _QuitSignal(0, print: true);
          if (!quiet) _emit(ps);
          _flushAppends();
          idx++;
          ps = lines[idx];
        case 'N':
          if (idx + 1 >= lines.length) throw const _QuitSignal(0, print: true);
          idx++;
          ps = '$ps\n${lines[idx]}';
        case 'h':
          hold = ps;
        case 'H':
          hold = '$hold\n$ps';
        case 'g':
          ps = hold;
        case 'G':
          ps = '$ps\n$hold';
        case 'x':
          final t = ps;
          ps = hold;
          hold = t;
      }
    }
    return true;
  }

  (String, bool) _substitute(_Cmd c, String input) {
    final re = c.re!;
    final b = StringBuffer();
    var last = 0;
    var count = 0;
    var changed = false;
    for (final m in re.allMatches(input)) {
      count++;
      if (count < c.nth || (!c.global && count > c.nth)) continue;
      b
        ..write(input.substring(last, m.start))
        ..write(_expand(c.replacement, m));
      last = m.end;
      changed = true;
      if (!c.global) break;
    }
    if (!changed) return (input, false);
    b.write(input.substring(last));
    return (b.toString(), true);
  }

  /// Expands `&`, `\1`..`\9`, `\n`, `\t` and `\U` `\L` `\u` `\l` `\E`.
  static String _expand(String rep, Match m) {
    final b = StringBuffer();
    var mode = '';
    var once = '';
    void put(String s) {
      if (s.isEmpty) return;
      var t = mode == 'U' ? s.toUpperCase() : (mode == 'L' ? s.toLowerCase() : s);
      if (once.isNotEmpty) {
        t = (once == 'u' ? t[0].toUpperCase() : t[0].toLowerCase()) + t.substring(1);
        once = '';
      }
      b.write(t);
    }

    for (var i = 0; i < rep.length; i++) {
      final c = rep[i];
      if (c == '&') {
        put(m[0] ?? '');
      } else if (c == r'\' && i + 1 < rep.length) {
        final n = rep[++i];
        if (RegExp(r'\d').hasMatch(n)) {
          final g = int.parse(n);
          put(g <= m.groupCount ? m[g] ?? '' : '');
        } else if (n == 'n') {
          put('\n');
        } else if (n == 't') {
          put('\t');
        } else if (n == 'U' || n == 'L') {
          mode = n;
        } else if (n == 'E') {
          mode = '';
        } else if (n == 'u' || n == 'l') {
          once = n;
        } else {
          put(n);
        }
      } else {
        put(c);
      }
    }
    return b.toString();
  }
}

Future<int> _sed(ShellContext ctx, List<String> args) async {
  // `sed -i ''` (BSD style) passes an empty suffix as a separate argument.
  final pre = <String>[];
  for (var k = 0; k < args.length; k++) {
    pre.add(args[k]);
    if (args[k] == '-i' && k + 1 < args.length && args[k + 1].isEmpty) k++;
  }
  final scripts = <String>[];
  var quiet = false;
  var inPlace = false;
  var flavor = RegexFlavor.basic;
  var separate = false;
  final operands = <String>[];
  for (var k = 0; k < pre.length; k++) {
    final a = pre[k];
    if (a == '--') {
      operands.addAll(pre.sublist(k + 1));
      break;
    }
    if (a.startsWith('--')) {
      final name = a.split('=').first;
      switch (name) {
        case '--quiet' || '--silent':
          quiet = true;
        case '--in-place':
          inPlace = true;
        case '--regexp-extended':
          flavor = RegexFlavor.extended;
        case '--separate':
          separate = true;
        case '--expression':
          scripts.add(a.contains('=') ? a.substring(a.indexOf('=') + 1) : (++k < pre.length ? pre[k] : ''));
        case '--posix' || '--debug' || '--sandbox' || '--follow-symlinks' || '--null-data':
          break;
        default:
          throw CommandError("unknown option -- '${a.substring(2)}'", 1);
      }
      continue;
    }
    if (a.length > 1 && a.startsWith('-')) {
      for (var j = 1; j < a.length; j++) {
        final c = a[j];
        switch (c) {
          case 'n':
            quiet = true;
          case 'i':
            inPlace = true;
            j = a.length; // The rest is a backup suffix, which we ignore.
          case 'E' || 'r':
            flavor = RegexFlavor.extended;
          case 's':
            separate = true;
          case 'u' || 'z':
            break;
          case 'e':
            final rest = a.substring(j + 1);
            if (rest.isNotEmpty) {
              scripts.add(rest);
            } else if (++k < pre.length) {
              scripts.add(pre[k]);
            } else {
              throw const CommandError("option requires an argument -- 'e'");
            }
            j = a.length;
          case 'f':
            throw const CommandError('-f script files are not supported; pass the script with -e');
          default:
            throw CommandError("invalid option -- '$c'");
        }
      }
      continue;
    }
    operands.add(a);
  }
  if (scripts.isEmpty) {
    if (operands.isEmpty) {
      throw const CommandError('no script specified\nUsage: sed [OPTION]... {script} [input-file]...');
    }
    scripts.add(operands.removeAt(0));
  }
  final parser = _SedParser(scripts.join('\n'), flavor);
  final cmds = parser.parse();

  if (inPlace) {
    if (operands.isEmpty) throw const CommandError('no input files');
    var status = 0;
    for (final op in operands) {
      final text = await readOperand(ctx, 'sed', op);
      if (text == null) {
        status = 2;
        continue;
      }
      for (final c in cmds) {
        _reset(c);
      }
      final run = _SedRun(cmds, splitLines(text), quiet: quiet);
      final code = run.run();
      var result = run.out.toString();
      if (text.isNotEmpty && !text.endsWith('\n') && result.endsWith('\n')) {
        result = result.substring(0, result.length - 1);
      }
      await ctx.fs.writeText(ctx.resolve(op), result);
      if (code != 0) return code;
    }
    return status;
  }

  final inputs = operands.isEmpty ? ['-'] : operands;
  var status = 0;
  final groups = <String>[];
  if (separate) {
    for (final op in inputs) {
      final t = await readOperand(ctx, 'sed', op);
      if (t == null) {
        status = 2;
      } else {
        groups.add(t);
      }
    }
  } else {
    final b = StringBuffer();
    for (final op in inputs) {
      final t = await readOperand(ctx, 'sed', op);
      if (t == null) {
        status = 2;
        continue;
      }
      if (b.isNotEmpty && !b.toString().endsWith('\n')) b.write('\n');
      b.write(t);
    }
    groups.add(b.toString());
  }
  for (final text in groups) {
    for (final c in cmds) {
      _reset(c);
    }
    final run = _SedRun(cmds, splitLines(text), quiet: quiet);
    final code = run.run();
    var result = run.out.toString();
    if (text.isNotEmpty && !text.endsWith('\n') && result.endsWith('\n')) {
      result = result.substring(0, result.length - 1);
    }
    ctx.stdout.write(result);
    if (code != 0) return code;
  }
  return status;
}

void _reset(_Cmd c) {
  c.active = false;
  for (final b in c.block) {
    _reset(b);
  }
}
