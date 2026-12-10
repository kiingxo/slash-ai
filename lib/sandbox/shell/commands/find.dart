/// `find` and `xargs`.
library;

import '../../vfs.dart';
import '../context.dart';
import '../escapes.dart';
import '../glob.dart';
import 'common.dart';

/// The `find` and `xargs` builtins.
Map<String, ShellCommand> findCommands() => {'find': _find, 'xargs': _xargs};

class _Entry {
  _Entry(this.path, this.display, this.stat, this.depth);
  final String path;
  final String display;
  final VfsStat stat;
  final int depth;
  bool prune = false;
}

typedef _Test = Future<bool> Function(_Entry e);

class _QuitFind implements Exception {
  const _QuitFind();
}

class _FindParser {
  _FindParser(this.ctx, this.tokens);
  final ShellContext ctx;
  final List<String> tokens;
  int p = 0;
  int? maxDepth;
  int minDepth = 0;
  bool hasAction = false;
  final deletions = <_Entry>[];
  final batches = <(List<String>, List<String>)>[];

  String arg(String opt) {
    if (p >= tokens.length) throw CommandError("missing argument to `$opt'");
    return tokens[p++];
  }

  _Test parse() {
    if (tokens.isEmpty) return (_) async => true;
    final e = _or();
    if (p < tokens.length) {
      throw CommandError(
        tokens[p] == ')'
            ? "invalid expression; you have too many ')'"
            : "paths must precede expression: `${tokens[p]}'",
      );
    }
    return e;
  }

  _Test _or() {
    var left = _and();
    while (p < tokens.length && (tokens[p] == '-o' || tokens[p] == '-or')) {
      p++;
      final a = left;
      final b = _and();
      left = (e) async => await a(e) || await b(e);
    }
    return left;
  }

  _Test _and() {
    var left = _not();
    while (p < tokens.length && !const {'-o', '-or', ')'}.contains(tokens[p])) {
      if (tokens[p] == '-a' || tokens[p] == '-and') p++;
      final a = left;
      final b = _not();
      left = (e) async => await a(e) && await b(e);
    }
    return left;
  }

  _Test _not() {
    if (p < tokens.length && (tokens[p] == '!' || tokens[p] == '-not')) {
      p++;
      final inner = _not();
      return (e) async => !await inner(e);
    }
    return _primary();
  }

  _Test _numeric(String opt, String spec, num Function(_Entry) value) {
    final m = RegExp(r'^([+-]?)(\d+)$').firstMatch(spec);
    if (m == null) throw CommandError("invalid argument `$spec' to `$opt'");
    final n = int.parse(m[2]!);
    return (e) async {
      final v = value(e);
      return switch (m[1]) {
        '+' => v > n,
        '-' => v < n,
        _ => v == n,
      };
    };
  }

  _Test _primary() {
    if (p >= tokens.length) throw const CommandError('expected an expression');
    final t = tokens[p++];
    switch (t) {
      case '(':
        final inner = _or();
        if (p >= tokens.length || tokens[p] != ')') {
          throw const CommandError("invalid expression; I was expecting to find a ')' somewhere but did not see one.");
        }
        p++;
        return inner;
      case '-name' || '-iname':
        final pat = arg(t);
        final ci = t == '-iname';
        return (e) async => globMatch(pat, _name(e.display), caseInsensitive: ci);
      case '-path' || '-wholename' || '-ipath' || '-iwholename':
        final pat = arg(t);
        final ci = t.startsWith('-i');
        return (e) async => globMatch(pat, e.display, caseInsensitive: ci);
      case '-regex' || '-iregex':
        final re = RegExp('^(?:${arg(t)})\$', caseSensitive: t == '-regex');
        return (e) async => re.hasMatch(e.display);
      case '-type' || '-xtype':
        final types = arg(t).split(',');
        for (final ty in types) {
          if (!const {'f', 'd', 'l', 'b', 'c', 'p', 's'}.contains(ty)) {
            throw CommandError('Unknown argument to -type: $ty');
          }
        }
        return (e) async => types.contains(e.stat.isDir ? 'd' : 'f');
      case '-maxdepth':
        maxDepth = parseCount(arg(t), 'argument to -maxdepth');
        return (_) async => true;
      case '-mindepth':
        minDepth = parseCount(arg(t), 'argument to -mindepth');
        return (_) async => true;
      case '-depth' || '-xdev' || '-mount' || '-follow' || '-noleaf' || '-L' || '-P' || '-H':
        return (_) async => true;
      case '-true':
        return (_) async => true;
      case '-false':
        return (_) async => false;
      case '-empty':
        return (e) async => e.stat.isDir ? (await ctx.fs.list(e.path)).isEmpty : e.stat.size == 0;
      case '-size':
        final spec = arg(t);
        final m = RegExp(r'^([+-]?\d+)([ckMGbw]?)$').firstMatch(spec);
        if (m == null) throw CommandError("invalid -size type in `$spec'");
        final unit = switch (m[2]) {
          'c' => 1,
          'w' => 2,
          'k' => 1024,
          'M' => 1024 * 1024,
          'G' => 1024 * 1024 * 1024,
          _ => 512,
        };
        return _numeric(t, m[1]!, (e) => (e.stat.size / unit).ceil());
      case '-mtime' || '-mmin':
        final spec = arg(t);
        final perMinute = t == '-mmin';
        return _numeric(t, spec, (e) {
          final age = DateTime.now().difference(e.stat.modified);
          return perMinute ? age.inMinutes : age.inDays;
        });
      case '-newer':
        final ref = arg(t);
        return (e) async {
          final st = await ctx.fs.stat(ctx.resolve(ref));
          if (st == null) throw CommandError("'$ref': No such file or directory");
          return e.stat.modified.isAfter(st.modified);
        };
      case '-print':
        hasAction = true;
        return (e) async {
          ctx.stdout.writeln(e.display);
          return true;
        };
      case '-print0':
        hasAction = true;
        return (e) async {
          ctx.stdout.write('${e.display}\u0000');
          return true;
        };
      case '-printf':
        hasAction = true;
        final fmt = arg(t);
        return (e) async {
          ctx.stdout.write(_printf(fmt, e));
          return true;
        };
      case '-ls':
        hasAction = true;
        return (e) async {
          ctx.stdout.writeln(
            '${e.stat.isDir ? 'drwxr-xr-x' : '-rw-r--r--'} ${e.stat.size.toString().padLeft(8)} ${e.display}',
          );
          return true;
        };
      case '-prune':
        return (e) async {
          e.prune = true;
          return true;
        };
      case '-quit':
        return (_) async => throw const _QuitFind();
      case '-delete':
        hasAction = true;
        return (e) async {
          deletions.add(e);
          return true;
        };
      case '-exec' || '-execdir' || '-ok' || '-okdir':
        hasAction = true;
        final argv = <String>[];
        var plus = false;
        while (true) {
          if (p >= tokens.length) throw CommandError("missing argument to `$t'");
          final a = tokens[p++];
          if (a == ';') break;
          if (a == '+' && argv.isNotEmpty && argv.last == '{}') {
            plus = true;
            break;
          }
          argv.add(a);
        }
        if (argv.isEmpty) throw CommandError("missing argument to `$t'");
        final inDir = t.endsWith('dir');
        if (plus) {
          final batch = (argv.sublist(0, argv.length - 1), <String>[]);
          batches.add(batch);
          return (e) async {
            batch.$2.add(inDir ? './${_name(e.display)}' : e.display);
            return true;
          };
        }
        return (e) async {
          final name = inDir ? './${_name(e.display)}' : e.display;
          final cmd = [for (final a in argv) a.replaceAll('{}', name)];
          return await ctx.run(cmd, stdin: '') == 0;
        };
    }
    if (t.startsWith('-')) throw CommandError("unknown predicate `$t'");
    throw CommandError("paths must precede expression: `$t'");
  }

  String _printf(String fmt, _Entry e) {
    final s = fmt.replaceAllMapped(RegExp(r'%([pfshdPyTm%])'), (m) {
      return switch (m[1]) {
        'p' => e.display,
        'f' => _name(e.display),
        's' => '${e.stat.size}',
        'h' => VfsPath.dirname(e.display).isEmpty ? '.' : VfsPath.dirname(e.display),
        'd' => '${e.depth}',
        'P' => e.display.contains('/') ? e.display.substring(e.display.indexOf('/') + 1) : '',
        'y' => e.stat.isDir ? 'd' : 'f',
        'm' => e.stat.isDir ? '755' : '644',
        'T' => e.stat.modified.toIso8601String(),
        _ => '%',
      };
    });
    return decodeEscapes(s, mode: EscapeMode.printf).$1;
  }
}

String _name(String display) {
  final s = display.length > 1 ? display.replaceFirst(RegExp(r'/+$'), '') : display;
  return VfsPath.basename(s);
}

Future<int> _find(ShellContext ctx, List<String> args) async {
  var i = 0;
  final roots = <String>[];
  while (i < args.length && !args[i].startsWith('-') && args[i] != '(' && args[i] != '!') {
    roots.add(args[i++]);
  }
  final parser = _FindParser(ctx, args.sublist(i));
  var expr = parser.parse();
  if (!parser.hasAction) {
    final test = expr;
    expr = (e) async {
      if (await test(e)) ctx.stdout.writeln(e.display);
      return true;
    };
  }
  var status = 0;

  Future<void> visit(_Entry e) async {
    if (ctx.cancelled) return;
    if (e.depth >= parser.minDepth) await expr(e);
    if (!e.stat.isDir || e.prune) return;
    if (parser.maxDepth != null && e.depth >= parser.maxDepth!) return;
    final List<VfsStat> children;
    try {
      children = await ctx.fs.list(e.path);
    } on VfsException catch (err) {
      ctx.stderr.writeln("find: '${e.display}': ${err.message}");
      status = 1;
      return;
    }
    for (final c in children) {
      await visit(_Entry(c.path, joinDisplay(e.display, c.name), c, e.depth + 1));
    }
  }

  try {
    for (final root in roots.isEmpty ? ['.'] : roots) {
      final path = ctx.resolve(root);
      final st = await ctx.fs.stat(path);
      if (st == null) {
        ctx.stderr.writeln("find: '$root': No such file or directory");
        status = 1;
        continue;
      }
      await visit(_Entry(path, root, st, 0));
    }
  } on _QuitFind {
    // `-quit` stops the walk; batched commands still run.
  }
  for (final (cmd, items) in parser.batches) {
    if (items.isEmpty) continue;
    if (await ctx.run([...cmd, ...items], stdin: '') != 0) status = 1;
  }
  for (final e in parser.deletions.reversed) {
    if (e.path.isEmpty) continue;
    try {
      await ctx.fs.delete(e.path);
    } on VfsException catch (err) {
      ctx.stderr.writeln("find: cannot delete '${e.display}': ${err.message.split(':').first}");
      status = 1;
    }
  }
  return status;
}

/// Splits xargs input into words, honouring quotes and backslashes.
List<String> _xargsWords(String input) {
  final out = <String>[];
  final b = StringBuffer();
  var inWord = false;
  String? quote;
  for (var i = 0; i < input.length; i++) {
    final c = input[i];
    if (quote != null) {
      if (c == quote) {
        quote = null;
      } else {
        b.write(c);
      }
      continue;
    }
    if (c == '"' || c == "'") {
      quote = c;
      inWord = true;
    } else if (c == r'\' && i + 1 < input.length) {
      b.write(input[++i]);
      inWord = true;
    } else if (c == ' ' || c == '\t' || c == '\n') {
      if (inWord) out.add(b.toString());
      b.clear();
      inWord = false;
    } else {
      b.write(c);
      inWord = true;
    }
  }
  if (quote != null) {
    throw CommandError(
      'unmatched ${quote == '"' ? 'double' : 'single'} quote; by default quotes are special to xargs unless you use the -0 option',
    );
  }
  if (inWord) out.add(b.toString());
  return out;
}

Future<int> _xargs(ShellContext ctx, List<String> args) async {
  int? maxArgs;
  int? maxLines;
  String? replace;
  String? delimiter;
  var noRunEmpty = false;
  var trace = false;
  String? argFile;
  var i = 0;
  String value(String a, String flag) {
    if (a.length > flag.length) return a.substring(flag.length);
    if (i + 1 >= args.length) throw CommandError("option requires an argument -- '${flag.substring(1)}'");
    return args[++i];
  }

  for (; i < args.length; i++) {
    final a = args[i];
    if (a == '--') {
      i++;
      break;
    }
    if (!a.startsWith('-') || a == '-') break;
    if (a.startsWith('-n')) {
      maxArgs = parseCount(value(a, '-n'), 'max-args');
    } else if (a.startsWith('-L')) {
      maxLines = parseCount(value(a, '-L'), 'max-lines');
    } else if (a.startsWith('-I')) {
      replace = value(a, '-I');
    } else if (a == '-i' || a.startsWith('--replace')) {
      replace = a.contains('=') ? a.substring(a.indexOf('=') + 1) : '{}';
    } else if (a == '-0' || a == '--null') {
      delimiter = '\u0000';
    } else if (a.startsWith('-d')) {
      delimiter = decodeEscapes(value(a, '-d'), mode: EscapeMode.printf).$1;
    } else if (a.startsWith('-a')) {
      argFile = value(a, '-a');
    } else if (a == '-r' || a == '--no-run-if-empty') {
      noRunEmpty = true;
    } else if (a == '-t' || a == '--verbose') {
      trace = true;
    } else if (a.startsWith('-P') || a.startsWith('-s')) {
      if (a.length == 2) i++;
    } else if (a == '-x' || a == '-p') {
      continue;
    } else {
      throw CommandError("invalid option -- '${a.substring(1)}'");
    }
  }
  final cmd = i < args.length ? args.sublist(i) : ['echo'];
  var input = ctx.stdin;
  if (argFile != null) {
    final t = await readOperand(ctx, 'xargs', argFile);
    if (t == null) return 1;
    input = t;
  }

  List<String> items;
  if (delimiter != null) {
    items = input.split(delimiter);
    if (items.isNotEmpty && items.last.isEmpty) items.removeLast();
    if (delimiter != '\u0000' && items.isNotEmpty && items.last.endsWith('\n') && delimiter != '\n') {
      items[items.length - 1] = items.last.substring(0, items.last.length - 1);
    }
  } else if (replace != null) {
    items = splitLines(input).map((l) => l.trimLeft()).where((l) => l.isNotEmpty).toList();
  } else {
    items = _xargsWords(input);
  }

  final invocations = <List<String>>[];
  if (replace != null) {
    for (final item in items) {
      invocations.add([for (final a in cmd) a.replaceAll(replace, item)]);
    }
  } else if (maxLines != null) {
    final lines = splitLines(input).where((l) => l.trim().isNotEmpty).toList();
    for (var k = 0; k < lines.length; k += maxLines) {
      final chunk = lines.sublist(k, (k + maxLines).clamp(0, lines.length));
      invocations.add([...cmd, ...chunk.expand(_xargsWords)]);
    }
  } else if (maxArgs != null && maxArgs > 0) {
    for (var k = 0; k < items.length; k += maxArgs) {
      invocations.add([...cmd, ...items.sublist(k, (k + maxArgs).clamp(0, items.length))]);
    }
  } else if (items.isNotEmpty) {
    invocations.add([...cmd, ...items]);
  }
  if (invocations.isEmpty && !noRunEmpty && replace == null) invocations.add(cmd);

  var status = 0;
  for (final argv in invocations) {
    if (ctx.cancelled) return 130;
    if (trace) ctx.stderr.writeln(argv.join(' '));
    final s = await ctx.run(argv, stdin: '');
    if (s == 127) return 127;
    if (s == 255) {
      ctx.stderr.writeln('xargs: ${argv.first}: exited with status 255; aborting');
      return 124;
    }
    if (s != 0) status = 123;
  }
  return status;
}
