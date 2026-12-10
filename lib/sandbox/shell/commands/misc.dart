/// Environment, test expressions and small utilities.
library;

import 'dart:async';
import 'dart:math' as math;

import '../context.dart';
import '../glob.dart';

/// The miscellaneous builtins by name.
Map<String, ShellCommand> miscCommands() => {
  'env': _env,
  'printenv': _printenv,
  'export': _export,
  'unset': _unset,
  'true': (ctx, args) async => 0,
  ':': (ctx, args) async => 0,
  'false': (ctx, args) async => 1,
  'test': (ctx, args) => _test(ctx, args, close: null),
  '[': (ctx, args) => _test(ctx, args, close: ']'),
  '[[': (ctx, args) => _test(ctx, args, close: ']]'),
  'which': _which,
  'sleep': _sleep,
  'date': _date,
  'help': _help,
  'whoami': (ctx, args) async {
    ctx.stdout.writeln(ctx.env['USER'] ?? 'agent');
    return 0;
  },
  'uname': (ctx, args) async {
    ctx.stdout.writeln(args.contains('-a') ? 'Sandbox sandbox 1.0 dart' : 'Sandbox');
    return 0;
  },
};

final _nameRe = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

Future<int> _env(ShellContext ctx, List<String> args) async {
  var env = Map.of(ctx.env);
  var i = 0;
  for (; i < args.length; i++) {
    final a = args[i];
    if (a == '-i' || a == '-' || a == '--ignore-environment') {
      env = {};
    } else if (a == '-u' && i + 1 < args.length) {
      env.remove(args[++i]);
    } else if (a == '--') {
      i++;
      break;
    } else if (a.contains('=') && _nameRe.hasMatch(a.substring(0, a.indexOf('=')))) {
      env[a.substring(0, a.indexOf('='))] = a.substring(a.indexOf('=') + 1);
    } else {
      break;
    }
  }
  if (i < args.length) return ctx.run(args.sublist(i), env: env, stdin: ctx.stdin);
  final keys = env.keys.toList()..sort();
  for (final k in keys) {
    ctx.stdout.writeln('$k=${env[k]}');
  }
  return 0;
}

Future<int> _printenv(ShellContext ctx, List<String> args) async {
  if (args.isEmpty) return _env(ctx, const []);
  var status = 0;
  for (final a in args) {
    final v = ctx.env[a];
    if (v == null) {
      status = 1;
    } else {
      ctx.stdout.writeln(v);
    }
  }
  return status;
}

Future<int> _export(ShellContext ctx, List<String> args) async {
  final names = args.where((a) => a != '-p' && a != '-n' && a != '--').toList();
  if (names.isEmpty) {
    final keys = ctx.env.keys.toList()..sort();
    for (final k in keys) {
      ctx.stdout.writeln('export $k="${ctx.env[k]!.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"');
    }
    return 0;
  }
  var status = 0;
  for (final a in names) {
    final eq = a.indexOf('=');
    final name = eq < 0 ? a : a.substring(0, eq);
    if (!_nameRe.hasMatch(name)) {
      ctx.stderr.writeln("export: `$a': not a valid identifier");
      status = 1;
      continue;
    }
    if (eq >= 0) ctx.env[name] = a.substring(eq + 1);
  }
  return status;
}

Future<int> _unset(ShellContext ctx, List<String> args) async {
  for (final a in args) {
    if (a == '-v' || a == '-f') continue;
    ctx.env.remove(a);
  }
  return 0;
}

/// Evaluator for `test`, `[` and `[[`.
class _TestExpr {
  _TestExpr(this.ctx, this.args, {required this.extended});
  final ShellContext ctx;
  final List<String> args;
  final bool extended;
  int p = 0;

  static const _unary = {
    '-e',
    '-f',
    '-d',
    '-s',
    '-r',
    '-w',
    '-x',
    '-L',
    '-h',
    '-z',
    '-n',
    '-p',
    '-S',
    '-b',
    '-c',
    '-t',
    '-v',
    '-a',
    '-o',
    '-g',
    '-u',
    '-k',
    '-O',
    '-G',
    '-N',
  };
  static const _binary = {
    '=',
    '==',
    '!=',
    '<',
    '>',
    '-eq',
    '-ne',
    '-lt',
    '-le',
    '-gt',
    '-ge',
    '-nt',
    '-ot',
    '-ef',
    '=~',
  };

  String get orOp => extended ? '||' : '-o';
  String get andOp => extended ? '&&' : '-a';

  Future<bool> run() async {
    if (args.isEmpty) return false;
    final v = await _or();
    if (p < args.length) throw CommandError('${args[p]}: unexpected argument', 2);
    return v;
  }

  Future<bool> _or() async {
    var v = await _and();
    while (p < args.length && args[p] == orOp) {
      p++;
      final r = await _and();
      v = v || r;
    }
    return v;
  }

  Future<bool> _and() async {
    var v = await _not();
    while (p < args.length && args[p] == andOp) {
      p++;
      final r = await _not();
      v = v && r;
    }
    return v;
  }

  Future<bool> _not() async {
    if (p + 1 < args.length && args[p] == '!') {
      p++;
      return !await _not();
    }
    return _primary();
  }

  Future<bool> _primary() async {
    if (p >= args.length) throw const CommandError('argument expected', 2);
    final a = args[p];
    if (p + 2 < args.length + 1 && p + 1 < args.length && _binary.contains(args[p + 1]) && p + 2 < args.length) {
      final op = args[p + 1];
      final b = args[p + 2];
      p += 3;
      return _binaryOp(a, op, b);
    }
    if (a == '(' && p + 1 < args.length) {
      p++;
      final v = await _or();
      if (p >= args.length || args[p] != ')') throw const CommandError("missing `)'", 2);
      p++;
      return v;
    }
    if (_unary.contains(a) && p + 1 < args.length && !(a == '-a' || a == '-o')) {
      p += 2;
      return _unaryOp(a, args[p - 1]);
    }
    p++;
    return a.isNotEmpty;
  }

  int _int(String s) {
    final v = int.tryParse(s.trim());
    if (v == null) throw CommandError('$s: integer expression expected', 2);
    return v;
  }

  Future<bool> _binaryOp(String a, String op, String b) async {
    switch (op) {
      case '=' || '==':
        return extended ? globMatch(b, a) : a == b;
      case '!=':
        return extended ? !globMatch(b, a) : a != b;
      case '<':
        return a.compareTo(b) < 0;
      case '>':
        return a.compareTo(b) > 0;
      case '=~':
        final m = RegExp(b).firstMatch(a);
        if (m != null) ctx.env['BASH_REMATCH'] = m[0]!;
        return m != null;
      case '-eq':
        return _int(a) == _int(b);
      case '-ne':
        return _int(a) != _int(b);
      case '-lt':
        return _int(a) < _int(b);
      case '-le':
        return _int(a) <= _int(b);
      case '-gt':
        return _int(a) > _int(b);
      case '-ge':
        return _int(a) >= _int(b);
      case '-nt' || '-ot':
        final sa = await ctx.fs.stat(ctx.resolve(a));
        final sb = await ctx.fs.stat(ctx.resolve(b));
        if (sa == null || sb == null) return op == '-nt' ? sa != null : sb != null;
        return op == '-nt' ? sa.modified.isAfter(sb.modified) : sa.modified.isBefore(sb.modified);
      case '-ef':
        return ctx.resolve(a) == ctx.resolve(b);
    }
    return false;
  }

  Future<bool> _unaryOp(String op, String arg) async {
    switch (op) {
      case '-z':
        return arg.isEmpty;
      case '-n':
        return arg.isNotEmpty;
      case '-v':
        return ctx.env.containsKey(arg);
      case '-t' || '-L' || '-h' || '-p' || '-S' || '-b' || '-c' || '-g' || '-u' || '-k':
        return false;
    }
    final st = await ctx.fs.stat(ctx.resolve(arg));
    if (st == null) return false;
    return switch (op) {
      '-f' => !st.isDir,
      '-d' => st.isDir,
      '-s' => st.isDir || st.size > 0,
      _ => true,
    };
  }
}

Future<int> _test(ShellContext ctx, List<String> args, {required String? close}) async {
  var a = args;
  if (close != null) {
    if (a.isEmpty || a.last != close) throw CommandError("missing `$close'", 2);
    a = a.sublist(0, a.length - 1);
  }
  return await _TestExpr(ctx, a, extended: close == ']]').run() ? 0 : 1;
}

Future<int> _which(ShellContext ctx, List<String> args) async {
  final names = ctx.commandNames.toSet();
  var status = 0;
  for (final a in args.where((a) => !a.startsWith('-'))) {
    if (names.contains(a)) {
      ctx.stdout.writeln('/usr/bin/$a');
    } else {
      ctx.stderr.writeln('which: no $a in sandbox (builtins: run `help` for the list)');
      status = 1;
    }
  }
  return status;
}

Future<int> _sleep(ShellContext ctx, List<String> args) async {
  if (args.isEmpty) throw const CommandError('missing operand');
  var total = 0.0;
  for (final a in args) {
    final m = RegExp(r'^(\d*\.?\d+)([smhd]?)$').firstMatch(a);
    if (m == null) throw CommandError("invalid time interval '$a'");
    total +=
        double.parse(m[1]!) *
        switch (m[2]) {
          'm' => 60,
          'h' => 3600,
          'd' => 86400,
          _ => 1,
        };
  }
  final end = DateTime.now().add(Duration(microseconds: (total * 1e6).round()));
  while (true) {
    final left = end.difference(DateTime.now());
    if (left <= Duration.zero) return 0;
    if (ctx.cancelled) return 130;
    await Future<void>.delayed(left < const Duration(milliseconds: 50) ? left : const Duration(milliseconds: 50));
  }
}

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _daysLong = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _monthsShort = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const _monthsLong = [
  'January', 'February', 'March', 'April', 'May', 'June', //
  'July', 'August', 'September', 'October', 'November', 'December',
];

/// Formats [t] with a `date +FORMAT` string.
String formatDate(DateTime t, String fmt, {required bool utc}) {
  String two(int v) => v.toString().padLeft(2, '0');
  final off = t.timeZoneOffset;
  final zone = '${off.isNegative ? '-' : '+'}${two(off.inHours.abs())}${two(off.inMinutes.abs() % 60)}';
  final dayOfYear = t.difference(DateTime(t.year)).inDays + 1;
  return fmt.replaceAllMapped(RegExp(r'%([-_0^#]?)([a-zA-Z%+])'), (m) {
    final s = switch (m[2]) {
      'Y' => '${t.year}',
      'C' => two(t.year ~/ 100),
      'y' => two(t.year % 100),
      'm' => two(t.month),
      'd' => two(t.day),
      'e' => t.day.toString().padLeft(2),
      'H' => two(t.hour),
      'I' => two(t.hour % 12 == 0 ? 12 : t.hour % 12),
      'M' => two(t.minute),
      'S' => two(t.second),
      'N' => (t.microsecond + t.millisecond * 1000).toString().padLeft(6, '0').padRight(9, '0'),
      'p' => t.hour < 12 ? 'AM' : 'PM',
      's' => '${t.millisecondsSinceEpoch ~/ 1000}',
      'F' => '${t.year}-${two(t.month)}-${two(t.day)}',
      'T' => '${two(t.hour)}:${two(t.minute)}:${two(t.second)}',
      'R' => '${two(t.hour)}:${two(t.minute)}',
      'D' => '${two(t.month)}/${two(t.day)}/${two(t.year % 100)}',
      'a' => _days[t.weekday - 1],
      'A' => _daysLong[t.weekday - 1],
      'b' || 'h' => _monthsShort[t.month - 1],
      'B' => _monthsLong[t.month - 1],
      'j' => dayOfYear.toString().padLeft(3, '0'),
      'u' => '${t.weekday}',
      'w' => '${t.weekday % 7}',
      'Z' => utc ? 'UTC' : t.timeZoneName,
      'z' => utc ? '+0000' : zone,
      'n' => '\n',
      't' => '\t',
      '%' => '%',
      _ => m[0]!,
    };
    return m[1] == '-' ? s.replaceFirst(RegExp(r'^[0 ]+(?=.)'), '') : s;
  });
}

Future<int> _date(ShellContext ctx, List<String> args) async {
  var utc = false;
  String? format;
  DateTime? when;
  String? iso;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a.startsWith('+')) {
      format = a.substring(1);
    } else if (a == '-u' || a == '--utc' || a == '--universal') {
      utc = true;
    } else if (a == '-R' || a == '--rfc-email') {
      format = '%a, %d %b %Y %H:%M:%S %z';
    } else if (a.startsWith('-I') || a.startsWith('--iso-8601')) {
      final spec = a.startsWith('-I') ? a.substring(2) : (a.contains('=') ? a.substring(a.indexOf('=') + 1) : '');
      iso = spec.isEmpty ? 'date' : spec;
    } else if (a == '-d' || a == '--date' || a.startsWith('--date=')) {
      final v = a.contains('=') ? a.substring(a.indexOf('=') + 1) : (i + 1 < args.length ? args[++i] : '');
      when = v.startsWith('@')
          ? DateTime.fromMillisecondsSinceEpoch((double.tryParse(v.substring(1)) ?? 0).round() * 1000)
          : (v == 'now' ? DateTime.now() : DateTime.tryParse(v));
      if (when == null) throw CommandError("invalid date '$v'");
    } else if (a == '-r' && i + 1 < args.length) {
      final st = await ctx.fs.stat(ctx.resolve(args[++i]));
      if (st == null) throw CommandError('${args[i]}: No such file or directory');
      when = st.modified;
    } else {
      throw CommandError("invalid date '$a'");
    }
  }
  var t = when ?? DateTime.now();
  if (utc) t = t.toUtc();
  if (iso != null) {
    format = switch (iso) {
      'hours' => '%Y-%m-%dT%H%z',
      'minutes' => '%Y-%m-%dT%H:%M%z',
      'seconds' => '%Y-%m-%dT%H:%M:%S%z',
      'ns' => '%Y-%m-%dT%H:%M:%S,%N%z',
      _ => '%Y-%m-%d',
    };
  }
  ctx.stdout.writeln(formatDate(t, format ?? '%a %b %e %H:%M:%S %Z %Y', utc: utc));
  return 0;
}

Future<int> _help(ShellContext ctx, List<String> args) async {
  final names = ctx.commandNames.toList()..sort();
  final width = names.fold<int>(0, (w, n) => math.max(w, n.length)) + 2;
  final perRow = math.max(1, 78 ~/ width);
  ctx.stdout
    ..writeln('Sandbox shell: a POSIX-like shell running inside the workspace.')
    ..writeln('Supports pipes, && || ; newlines, redirects (> >> < 2> 2>&1 &> <<EOF <<<), \$VAR,')
    ..writeln('\${VAR:-default} and other parameter forms, \$(...), \$((...)), globs (* ? [..] **),')
    ..writeln('{a,b} braces, if/case/for/while/until, functions, subshells and { } groups.')
    ..writeln()
    ..writeln('Commands:');
  for (var i = 0; i < names.length; i += perRow) {
    ctx.stdout.writeln(
      names.sublist(i, math.min(names.length, i + perRow)).map((n) => n.padRight(width)).join().trimRight(),
    );
  }
  return 0;
}
