/// `diff`: normal and unified output, built on Myers' algorithm.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../../vfs.dart';
import '../context.dart';
import 'common.dart';

/// The `diff` builtin.
Map<String, ShellCommand> diffCommands() => {'diff': _diff};

/// One step of an edit script: keep (` `), delete (`-`) or insert (`+`),
/// with indices into the old and new line lists.
typedef DiffOp = (String, int, int);

/// Edit distance beyond which the diff gives up on finding a minimal script.
const _maxEdits = 2000;

/// Computes a line edit script turning [a] into [b].
List<DiffOp> diffLines(List<String> a, List<String> b) {
  var start = 0;
  while (start < a.length && start < b.length && a[start] == b[start]) {
    start++;
  }
  var endA = a.length;
  var endB = b.length;
  while (endA > start && endB > start && a[endA - 1] == b[endB - 1]) {
    endA--;
    endB--;
  }
  return [
    for (var i = 0; i < start; i++) (' ', i, i),
    ..._myers(a, b, start, endA, start, endB),
    for (var i = 0; i < a.length - endA; i++) (' ', endA + i, endB + i),
  ];
}

List<DiffOp> _myers(List<String> a, List<String> b, int a0, int a1, int b0, int b1) {
  final n = a1 - a0;
  final m = b1 - b0;
  List<DiffOp> replaceAll() => [for (var i = a0; i < a1; i++) ('-', i, b0), for (var j = b0; j < b1; j++) ('+', a1, j)];
  if (n == 0 || m == 0) return replaceAll();
  final max = n + m;
  final off = max + 1;
  final v = Int32List(2 * max + 3);
  final trace = <Int32List>[];
  int? found;
  for (var d = 0; d <= max; d++) {
    for (var k = -d; k <= d; k += 2) {
      var x = (k == -d || (k != d && v[off + k - 1] < v[off + k + 1])) ? v[off + k + 1] : v[off + k - 1] + 1;
      var y = x - k;
      while (x < n && y < m && a[a0 + x] == b[b0 + y]) {
        x++;
        y++;
      }
      v[off + k] = x;
      if (x >= n && y >= m) {
        found = d;
        break;
      }
    }
    trace.add(Int32List.fromList(v.sublist(off - d, off + d + 1)));
    if (found != null) break;
    if (d > _maxEdits) return replaceAll();
  }
  final ops = <DiffOp>[];
  var x = n;
  var y = m;
  for (var d = found!; d > 0; d--) {
    final prev = trace[d - 1];
    int at(int k) => prev[k + d - 1];
    final k = x - y;
    final prevK = (k == -d || (k != d && at(k - 1) < at(k + 1))) ? k + 1 : k - 1;
    final prevX = at(prevK);
    final prevY = prevX - prevK;
    while (x > prevX && y > prevY) {
      ops.add((' ', a0 + x - 1, b0 + y - 1));
      x--;
      y--;
    }
    if (prevK == k + 1) {
      ops.add(('+', a0 + x, b0 + y - 1));
    } else {
      ops.add(('-', a0 + x - 1, b0 + y));
    }
    x = prevX;
    y = prevY;
  }
  while (x > 0 && y > 0) {
    ops.add((' ', a0 + x - 1, b0 + y - 1));
    x--;
    y--;
  }
  return ops.reversed.toList();
}

/// Renders [ops] as unified diff hunks (without the `---`/`+++` header).
void writeUnifiedHunks(
  StringSink out,
  List<String> a,
  List<String> b,
  List<DiffOp> ops, {
  int context = 3,
  bool aNoEol = false,
  bool bNoEol = false,
}) {
  final aBefore = List<int>.filled(ops.length + 1, 0);
  final bBefore = List<int>.filled(ops.length + 1, 0);
  for (var i = 0; i < ops.length; i++) {
    aBefore[i + 1] = aBefore[i] + (ops[i].$1 != '+' ? 1 : 0);
    bBefore[i + 1] = bBefore[i] + (ops[i].$1 != '-' ? 1 : 0);
  }
  String range(int start, int len) => len == 1 ? '${start + 1}' : '${len == 0 ? start : start + 1},$len';
  var i = 0;
  while (i < ops.length) {
    if (ops[i].$1 == ' ') {
      i++;
      continue;
    }
    final start = math.max(0, i - context);
    var j = i;
    int end;
    while (true) {
      while (j < ops.length && ops[j].$1 != ' ') {
        j++;
      }
      var k = j;
      while (k < ops.length && ops[k].$1 == ' ') {
        k++;
      }
      if (k < ops.length && k - j <= 2 * context) {
        j = k;
        continue;
      }
      end = math.min(ops.length, j + context);
      break;
    }
    out.writeln(
      '@@ -${range(aBefore[start], aBefore[end] - aBefore[start])} '
      '+${range(bBefore[start], bBefore[end] - bBefore[start])} @@',
    );
    for (var h = start; h < end; h++) {
      final (kind, ai, bi) = ops[h];
      out.writeln(kind == '+' ? '+${_text(b[bi])}' : '$kind${_text(a[ai])}');
      final noEol = kind == '+' ? (bNoEol && bi == b.length - 1) : (aNoEol && ai == a.length - 1);
      if (noEol) out.writeln(r'\ No newline at end of file');
    }
    i = end;
  }
}

/// Strips the end-of-file marker added to lines lacking a final newline.
String _text(String line) => line.endsWith(_noEol) ? line.substring(0, line.length - _noEol.length) : line;

const _noEol = '\u0000<no-eol>';

void _normal(StringSink out, List<String> a, List<String> b, List<DiffOp> ops, bool aNoEol, bool bNoEol) {
  String range(int first, int count) => count <= 1 ? '$first' : '$first,${first + count - 1}';
  var i = 0;
  var aLine = 0;
  var bLine = 0;
  while (i < ops.length) {
    if (ops[i].$1 == ' ') {
      aLine++;
      bLine++;
      i++;
      continue;
    }
    final dels = <int>[];
    final ins = <int>[];
    while (i < ops.length && ops[i].$1 != ' ') {
      if (ops[i].$1 == '-') {
        dels.add(ops[i].$2);
      } else {
        ins.add(ops[i].$3);
      }
      i++;
    }
    final header = dels.isEmpty
        ? '${aLine}a${range(bLine + 1, ins.length)}'
        : ins.isEmpty
        ? '${range(aLine + 1, dels.length)}d$bLine'
        : '${range(aLine + 1, dels.length)}c${range(bLine + 1, ins.length)}';
    out.writeln(header);
    for (final d in dels) {
      out.writeln('< ${_text(a[d])}');
      if (aNoEol && d == a.length - 1) out.writeln(r'\ No newline at end of file');
    }
    if (dels.isNotEmpty && ins.isNotEmpty) out.writeln('---');
    for (final n in ins) {
      out.writeln('> ${_text(b[n])}');
      if (bNoEol && n == b.length - 1) out.writeln(r'\ No newline at end of file');
    }
    aLine += dels.length;
    bLine += ins.length;
  }
}

class _DiffOptions {
  bool unified = false;
  int context = 3;
  bool brief = false;
  bool ignoreCase = false;
  bool ignoreAllSpace = false;
  bool ignoreSpaceChange = false;
  bool ignoreBlank = false;
  bool absentAsEmpty = false;
  bool reportIdentical = false;
  bool recursive = false;
  final labels = <String>[];
}

Future<int> _diff(ShellContext ctx, List<String> args) async {
  final pre = [
    for (final a in args) RegExp(r'^-U?\d+$').hasMatch(a) && a != '-0' ? '-U${a.replaceAll(RegExp(r'[^0-9]'), '')}' : a,
  ];
  final o = getopt(
    pre,
    flags: 'uqiwbBNsraTtp',
    valued: 'UL',
    long: {
      'unified': 'u',
      'brief': 'q',
      'ignore-case': 'i',
      'ignore-all-space': 'w',
      'ignore-space-change': 'b',
      'ignore-blank-lines': 'B',
      'new-file': 'N',
      'report-identical-files': 's',
      'recursive': 'r',
      'text': 'a',
      'label': 'L',
      'color': 'color',
      'strip-trailing-cr': 'cr',
    },
    longValued: {'L'},
  );
  final opts = _DiffOptions()
    ..unified = o.has('u') || o.has('U')
    ..context = o.has('U') ? parseCount(o.value('U'), 'context length') : 3
    ..brief = o.has('q')
    ..ignoreCase = o.has('i')
    ..ignoreAllSpace = o.has('w')
    ..ignoreSpaceChange = o.has('b')
    ..ignoreBlank = o.has('B')
    ..absentAsEmpty = o.has('N')
    ..reportIdentical = o.has('s')
    ..recursive = o.has('r');
  opts.labels.addAll(o.values('L'));
  if (o.operands.length != 2) {
    throw CommandError(
      o.operands.length < 2
          ? "missing operand after '${o.operands.isEmpty ? 'diff' : o.operands.first}'"
          : "extra operand '${o.operands[2]}'",
      2,
    );
  }
  return _diffPaths(ctx, opts, o.operands[0], o.operands[1], top: true);
}

Future<int> _diffPaths(ShellContext ctx, _DiffOptions opts, String left, String right, {bool top = false}) async {
  final lp = left == '-' ? null : ctx.resolve(left);
  final rp = right == '-' ? null : ctx.resolve(right);
  final ls = lp == null ? null : await ctx.fs.stat(lp);
  final rs = rp == null ? null : await ctx.fs.stat(rp);
  if (lp != null && ls == null && !opts.absentAsEmpty) {
    ctx.stderr.writeln('diff: $left: No such file or directory');
    return 2;
  }
  if (rp != null && rs == null && !opts.absentAsEmpty) {
    ctx.stderr.writeln('diff: $right: No such file or directory');
    return 2;
  }
  final lDir = ls?.isDir ?? false;
  final rDir = rs?.isDir ?? false;
  if (lDir && rDir) {
    if (!opts.recursive && !top) {
      ctx.stdout.writeln('Common subdirectories: $left and $right');
      return 0;
    }
    return _diffDirs(ctx, opts, left, right, lp!, rp!);
  }
  if (lDir != rDir) {
    // `diff file dir` compares against dir/basename(file).
    if (lDir) return _diffPaths(ctx, opts, joinDisplay(left, VfsPath.basename(rp ?? right)), right);
    return _diffPaths(ctx, opts, left, joinDisplay(right, VfsPath.basename(lp ?? left)));
  }
  final aText = lp == null ? ctx.stdin : (await ctx.fs.readText(lp) ?? '');
  final bText = rp == null ? ctx.stdin : (await ctx.fs.readText(rp) ?? '');
  return _diffTexts(ctx, opts, left, right, aText, bText);
}

Future<int> _diffDirs(ShellContext ctx, _DiffOptions opts, String left, String right, String lp, String rp) async {
  final ln = {for (final e in await ctx.fs.list(lp)) e.name};
  final rn = {for (final e in await ctx.fs.list(rp)) e.name};
  var status = 0;
  for (final name in ({...ln, ...rn}.toList()..sort())) {
    if (ctx.cancelled) break;
    final l = joinDisplay(left, name);
    final r = joinDisplay(right, name);
    if (!rn.contains(name) && !opts.absentAsEmpty) {
      ctx.stdout.writeln('Only in $left: $name');
      status = 1;
      continue;
    }
    if (!ln.contains(name) && !opts.absentAsEmpty) {
      ctx.stdout.writeln('Only in $right: $name');
      status = 1;
      continue;
    }
    final lSt = await ctx.fs.stat(VfsPath.join(lp, name));
    final rSt = await ctx.fs.stat(VfsPath.join(rp, name));
    if ((lSt?.isDir ?? false) && (rSt?.isDir ?? false)) {
      final s = opts.recursive
          ? await _diffDirs(ctx, opts, l, r, VfsPath.join(lp, name), VfsPath.join(rp, name))
          : await _diffPaths(ctx, opts, l, r);
      status = math.max(status, s);
      continue;
    }
    if ((lSt?.isDir ?? false) != (rSt?.isDir ?? false) && lSt != null && rSt != null) {
      ctx.stdout.writeln(
        'File $l is a ${lSt.isDir ? 'directory' : 'regular file'} while file $r is a ${rSt.isDir ? 'directory' : 'regular file'}',
      );
      status = 1;
      continue;
    }
    final aText = lSt == null ? '' : await ctx.fs.readText(VfsPath.join(lp, name)) ?? '';
    final bText = rSt == null ? '' : await ctx.fs.readText(VfsPath.join(rp, name)) ?? '';
    if (aText == bText) continue;
    if (!opts.brief) ctx.stdout.writeln('diff ${opts.recursive ? '-r ' : ''}${opts.unified ? '-u ' : ''}$l $r');
    status = math.max(status, await _diffTexts(ctx, opts, l, r, aText, bText));
  }
  return status;
}

Future<int> _diffTexts(
  ShellContext ctx,
  _DiffOptions opts,
  String left,
  String right,
  String aText,
  String bText,
) async {
  List<String> lines(String t) {
    final l = splitLines(t);
    if (t.isNotEmpty && !t.endsWith('\n')) l[l.length - 1] = '${l.last}$_noEol';
    return l;
  }

  final a = lines(aText);
  final b = lines(bText);
  String key(String s) {
    var k = s;
    if (opts.ignoreAllSpace) k = k.replaceAll(RegExp(r'\s+'), '');
    if (opts.ignoreSpaceChange) k = k.replaceAll(RegExp(r'\s+'), ' ').trimRight();
    if (opts.ignoreCase) k = k.toLowerCase();
    return k;
  }

  final transform = opts.ignoreAllSpace || opts.ignoreSpaceChange || opts.ignoreCase;
  final ka = transform ? a.map(key).toList() : a;
  final kb = transform ? b.map(key).toList() : b;
  var ops = diffLines(ka, kb);
  if (opts.ignoreBlank) {
    final changesOnlyBlank = ops
        .where((op) => op.$1 != ' ')
        .every((op) => (op.$1 == '-' ? a[op.$2] : b[op.$3]).trim().isEmpty);
    if (changesOnlyBlank) ops = const [];
  }
  final differ = ops.any((op) => op.$1 != ' ');
  if (!differ) {
    if (opts.reportIdentical) ctx.stdout.writeln('Files $left and $right are identical');
    return 0;
  }
  if (opts.brief) {
    ctx.stdout.writeln('Files $left and $right differ');
    return 1;
  }
  final aNoEol = aText.isNotEmpty && !aText.endsWith('\n');
  final bNoEol = bText.isNotEmpty && !bText.endsWith('\n');
  if (opts.unified) {
    ctx.stdout
      ..writeln('--- ${opts.labels.isNotEmpty ? opts.labels[0] : left}')
      ..writeln('+++ ${opts.labels.length > 1 ? opts.labels[1] : right}');
    writeUnifiedHunks(ctx.stdout, a, b, ops, context: opts.context, aNoEol: aNoEol, bNoEol: bNoEol);
  } else {
    _normal(ctx.stdout, a, b, ops, aNoEol, bNoEol);
  }
  return 1;
}
