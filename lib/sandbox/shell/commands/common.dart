/// Helpers shared by the builtin commands: option parsing and file input.
library;

import '../../vfs.dart';
import '../context.dart';

/// Options and operands parsed by [getopt].
class Opts {
  const Opts(this.list, this.operands);

  /// Options in command-line order as (key, value) pairs.
  final List<(String, String?)> list;
  final List<String> operands;

  bool has(String key) => list.any((e) => e.$1 == key);

  /// The last value given for [key].
  String? value(String key) {
    String? v;
    for (final e in list) {
      if (e.$1 == key) v = e.$2;
    }
    return v;
  }

  /// Every value given for [key], in order.
  List<String> values(String key) => [
    for (final e in list)
      if (e.$1 == key && e.$2 != null) e.$2!,
  ];

  /// How many times [key] was given (for `-uu` style flags).
  int count(String key) => list.where((e) => e.$1 == key).length;
}

/// GNU-style option parsing. [flags] are short options without a value,
/// [valued] short options with one. [long] maps long names to keys; keys in
/// [longValued] take a value (`--name=v` or `--name v`). With [permute],
/// options may follow operands; `--` ends options.
Opts getopt(
  List<String> args, {
  String flags = '',
  String valued = '',
  Map<String, String> long = const {},
  Set<String> longValued = const {},
  bool permute = true,
}) {
  final list = <(String, String?)>[];
  final operands = <String>[];
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '--') {
      operands.addAll(args.sublist(i + 1));
      break;
    }
    if (a.startsWith('--')) {
      final eq = a.indexOf('=');
      final name = eq < 0 ? a.substring(2) : a.substring(2, eq);
      final key = long[name];
      if (key == null) throw CommandError("unrecognized option '$a'", 2);
      if (longValued.contains(key)) {
        if (eq >= 0) {
          list.add((key, a.substring(eq + 1)));
        } else if (i + 1 < args.length) {
          list.add((key, args[++i]));
        } else {
          throw CommandError("option '--$name' requires an argument", 2);
        }
      } else {
        list.add((key, eq >= 0 ? a.substring(eq + 1) : null));
      }
      continue;
    }
    if (a.length > 1 && a.startsWith('-')) {
      for (var j = 1; j < a.length; j++) {
        final c = a[j];
        if (valued.contains(c)) {
          final rest = a.substring(j + 1);
          if (rest.isNotEmpty) {
            list.add((c, rest));
          } else if (i + 1 < args.length) {
            list.add((c, args[++i]));
          } else {
            throw CommandError("option requires an argument -- '$c'", 2);
          }
          break;
        }
        if (!flags.contains(c)) throw CommandError("invalid option -- '$c'", 2);
        list.add((c, null));
      }
      continue;
    }
    operands.add(a);
    if (!permute) {
      operands.addAll(args.sublist(i + 1));
      break;
    }
  }
  return Opts(list, operands);
}

/// Rewrites `-5` as `-n 5` (and `+5` as `-n +5` when [plus]), for head/tail.
List<String> numericShorthand(List<String> args, {bool plus = false}) {
  final out = <String>[];
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    final afterOption = i > 0 && (args[i - 1] == '-n' || args[i - 1] == '-c');
    if (!afterOption && RegExp(r'^-\d+$').hasMatch(a)) {
      out.addAll(['-n', a.substring(1)]);
    } else if (!afterOption && plus && RegExp(r'^\+\d+$').hasMatch(a)) {
      out.addAll(['-n', a]);
    } else {
      out.add(a);
    }
  }
  return out;
}

/// Reads [operand] as text: `-` is stdin. Prints a coreutils-style error and
/// returns null when it is missing or a directory.
Future<String?> readOperand(ShellContext ctx, String cmd, String operand) async {
  if (operand == '-' || operand == '/dev/stdin') return ctx.stdin;
  if (operand == '/dev/null') return '';
  final path = ctx.resolve(operand);
  final st = await ctx.fs.stat(path);
  if (st == null) {
    ctx.stderr.writeln('$cmd: $operand: No such file or directory');
    return null;
  }
  if (st.isDir) {
    ctx.stderr.writeln('$cmd: $operand: Is a directory');
    return null;
  }
  return await ctx.fs.readText(path) ?? '';
}

/// Concatenates [operands] (or stdin when empty). The flag is true if any
/// operand could not be read.
Future<(String, bool)> readInputs(ShellContext ctx, String cmd, List<String> operands) async {
  if (operands.isEmpty) return (ctx.stdin, false);
  final b = StringBuffer();
  var failed = false;
  for (final op in operands) {
    final t = await readOperand(ctx, cmd, op);
    if (t == null) {
      failed = true;
      continue;
    }
    b.write(t);
    if (t.isNotEmpty && !t.endsWith('\n')) b.write('\n');
  }
  return (b.toString(), failed);
}

/// Lines of [text] without terminators; a trailing newline adds no line.
List<String> splitLines(String text) {
  if (text.isEmpty) return [];
  final lines = text.split('\n');
  if (lines.last.isEmpty) lines.removeLast();
  return lines;
}

/// Lines of [text] each keeping its `\n` (the last may lack one).
List<String> splitLinesKeep(String text) {
  final out = <String>[];
  var start = 0;
  while (start < text.length) {
    final nl = text.indexOf('\n', start);
    if (nl < 0) {
      out.add(text.substring(start));
      break;
    }
    out.add(text.substring(start, nl + 1));
    start = nl + 1;
  }
  return out;
}

/// Writes each line followed by a newline.
void writeLines(StringSink out, Iterable<String> lines) {
  for (final l in lines) {
    out
      ..write(l)
      ..write('\n');
  }
}

/// Appends [rel] to the user-facing path [display].
String joinDisplay(String display, String rel) {
  if (rel.isEmpty) return display;
  if (display.isEmpty) return rel;
  return display.endsWith('/') ? '$display$rel' : '$display/$rel';
}

/// `/dir` → `dir` relative remainder of [path] under [base].
String relativeTo(String base, String path) =>
    base.isEmpty ? path : (path == base ? '' : path.substring(base.length + 1));

/// Whether the parent directory of [path] exists.
Future<bool> parentExists(Vfs fs, String path) async {
  final st = await fs.stat(VfsPath.dirname(path));
  return st != null && st.isDir;
}

/// Human-readable size like `1.5K` or `12M`.
String humanSize(int bytes) {
  const units = ['K', 'M', 'G', 'T'];
  if (bytes < 1024) return '$bytes';
  var v = bytes / 1024;
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return v < 10 ? '${(v * 10).ceil() / 10}${units[u]}' : '${v.ceil()}${units[u]}';
}

/// Parses a non-negative integer option value or throws a [CommandError].
int parseCount(String? v, String what) {
  final n = int.tryParse(v ?? '');
  if (n == null) throw CommandError("invalid $what: '$v'");
  return n;
}
