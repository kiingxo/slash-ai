/// Text commands: echo, printf, cat, head, tail, wc, sort, uniq, cut, tr, tee, seq.
library;

import 'dart:convert';
import 'dart:math' as math;

import '../context.dart';
import '../escapes.dart';
import '../regex.dart';
import 'common.dart';

/// The text-processing builtins by name.
Map<String, ShellCommand> textCommands() => {
  'echo': _echo,
  'printf': _printf,
  'cat': _cat,
  'less': _cat,
  'more': _cat,
  'head': _head,
  'tail': _tail,
  'wc': _wc,
  'sort': _sort,
  'uniq': _uniq,
  'cut': _cut,
  'tr': _tr,
  'tee': _tee,
  'seq': _seq,
  'rev': _rev,
  'tac': _tac,
  'nl': _nl,
};

Future<int> _echo(ShellContext ctx, List<String> args) async {
  var i = 0;
  var newline = true;
  var escapes = false;
  while (i < args.length && RegExp(r'^-[neE]+$').hasMatch(args[i])) {
    for (final c in args[i].substring(1).split('')) {
      if (c == 'n') newline = false;
      if (c == 'e') escapes = true;
      if (c == 'E') escapes = false;
    }
    i++;
  }
  var text = args.sublist(i).join(' ');
  if (escapes) {
    final (t, stop) = decodeEscapes(text);
    text = t;
    if (stop) newline = false;
  }
  ctx.stdout.write(newline ? '$text\n' : text);
  return 0;
}

final _specRe = RegExp(r'%([-+ #0]*)(\*|\d+)?(?:\.(\*|\d*))?([sdiouxXfFeEgGcbq])');

/// Formats [args] with a printf [format], reusing it while arguments remain.
/// Returns the output and whether a bad number was seen.
(String, bool) formatPrintf(String format, List<String> args) {
  final out = StringBuffer();
  var ai = 0;
  var bad = false;
  while (true) {
    var consumed = false;
    String next() {
      if (ai < args.length) {
        consumed = true;
        return args[ai++];
      }
      return '';
    }

    num number(String s, {bool integer = true}) {
      if (s.isEmpty) return 0;
      if (s.startsWith("'") || s.startsWith('"')) return s.length > 1 ? s.codeUnitAt(1) : 0;
      final t = s.trim();
      final v = integer
          ? (int.tryParse(t) ??
                (t.startsWith('0x') || t.startsWith('0X') ? int.tryParse(t.substring(2), radix: 16) : null) ??
                double.tryParse(t)?.truncate())
          : double.tryParse(t);
      if (v == null) {
        bad = true;
        return 0;
      }
      return v;
    }

    var i = 0;
    while (i < format.length) {
      final c = format[i];
      if (c == r'\') {
        var j = i + 1;
        if (j < format.length && RegExp(r'[0-7]').hasMatch(format[j])) {
          while (j < format.length && j - i <= 3 && RegExp(r'[0-7]').hasMatch(format[j])) {
            j++;
          }
        } else if (j < format.length && format[j] == 'x') {
          j++;
          while (j < format.length && j - i <= 3 && RegExp(r'[0-9a-fA-F]').hasMatch(format[j])) {
            j++;
          }
        } else {
          j = math.min(j + 1, format.length);
        }
        final (text, stop) = decodeEscapes(format.substring(i, j), mode: EscapeMode.printf);
        out.write(text);
        if (stop) return (out.toString(), bad);
        i = j;
        continue;
      }
      if (c != '%') {
        out.write(c);
        i++;
        continue;
      }
      if (i + 1 < format.length && format[i + 1] == '%') {
        out.write('%');
        i += 2;
        continue;
      }
      final m = _specRe.matchAsPrefix(format, i);
      if (m == null) {
        out.write('%');
        i++;
        continue;
      }
      i = m.end;
      final flags = m[1]!;
      var width = m[2] == '*' ? number(next()).toInt() : int.tryParse(m[2] ?? '');
      final precision = m[3] == null ? null : (m[3] == '*' ? number(next()).toInt() : int.tryParse(m[3]!) ?? 0);
      final left = flags.contains('-') || (width != null && width < 0);
      if (width != null && width < 0) width = -width;
      final conv = m[4]!;
      String body;
      var numeric = false;
      switch (conv) {
        case 's':
          body = next();
          if (precision != null && body.length > precision) body = body.substring(0, precision);
        case 'b':
          final (t, stop) = decodeEscapes(next());
          body = t;
          if (stop) {
            out.write(body);
            return (out.toString(), bad);
          }
        case 'c':
          final a = next();
          body = a.isEmpty ? '' : a[0];
        case 'q':
          final a = next();
          body = RegExp(r'^[A-Za-z0-9_./=:,+-]+$').hasMatch(a) ? a : "'${a.replaceAll("'", r"'\''")}'";
        case 'd' || 'i' || 'u':
          numeric = true;
          final v = number(next()).toInt();
          var digits = v.abs().toString();
          if (precision != null) digits = digits.padLeft(precision, '0');
          body = '${v < 0 ? '-' : (flags.contains('+') ? '+' : (flags.contains(' ') ? ' ' : ''))}$digits';
        case 'x' || 'X' || 'o':
          numeric = true;
          final v = number(next()).toInt();
          var digits = v.toRadixString(conv == 'o' ? 8 : 16);
          if (conv == 'X') digits = digits.toUpperCase();
          if (precision != null) digits = digits.padLeft(precision, '0');
          if (flags.contains('#') && v != 0) digits = '${conv == 'o' ? '0' : (conv == 'x' ? '0x' : '0X')}$digits';
          body = digits;
        default:
          numeric = true;
          final v = number(next(), integer: false).toDouble();
          final p = precision ?? 6;
          body = switch (conv) {
            'e' || 'E' => _expFormat(v, p, conv == 'E'),
            'g' || 'G' => _gFormat(v, p == 0 ? 1 : p),
            _ => v.toStringAsFixed(p),
          };
          if (v >= 0 && flags.contains('+')) body = '+$body';
      }
      if (width != null && body.length < width) {
        if (left) {
          body = body.padRight(width);
        } else if (numeric && flags.contains('0')) {
          final sign = body.startsWith('-') || body.startsWith('+') ? body[0] : '';
          body = sign + body.substring(sign.length).padLeft(width - sign.length, '0');
        } else {
          body = body.padLeft(width);
        }
      }
      out.write(body);
    }
    if (!consumed || ai >= args.length) break;
  }
  return (out.toString(), bad);
}

String _expFormat(double v, int p, bool upper) {
  var s = v.toStringAsExponential(p);
  s = s.replaceFirstMapped(RegExp(r'e([+-])(\d)$'), (m) => 'e${m[1]}0${m[2]}');
  return upper ? s.toUpperCase() : s;
}

String _gFormat(double v, int p) {
  if (v == 0) return '0';
  final exp = (math.log(v.abs()) / math.ln10).floor();
  if (exp < -4 || exp >= p) {
    var s = _expFormat(v, p - 1, false);
    s = s.replaceFirst(RegExp(r'\.?0+e'), 'e');
    return s;
  }
  var s = v.toStringAsFixed(math.max(0, p - 1 - exp));
  if (s.contains('.')) s = s.replaceFirst(RegExp(r'\.?0+$'), '');
  return s;
}

Future<int> _printf(ShellContext ctx, List<String> args) async {
  var a = args;
  String? variable;
  if (a.length >= 2 && a.first == '-v') {
    variable = a[1];
    a = a.sublist(2);
  }
  if (a.isNotEmpty && a.first == '--') a = a.sublist(1);
  if (a.isEmpty) throw const CommandError('usage: printf format [arguments]', 2);
  final (text, bad) = formatPrintf(a.first, a.sublist(1));
  if (variable != null) {
    ctx.env[variable] = text;
  } else {
    ctx.stdout.write(text);
  }
  if (bad) ctx.stderr.writeln('printf: invalid number');
  return bad ? 1 : 0;
}

Future<int> _cat(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'nbsEAvetTu',
    long: {'number': 'n', 'number-nonblank': 'b', 'squeeze-blank': 's', 'show-ends': 'E', 'show-all': 'A'},
  );
  final number = o.has('n');
  final nonblank = o.has('b');
  final squeeze = o.has('s');
  final ends = o.has('E') || o.has('A') || o.has('e');
  final plain = !number && !nonblank && !squeeze && !ends;
  var status = 0;
  var lineNo = 0;
  var prevBlank = false;
  for (final op in o.operands.isEmpty ? ['-'] : o.operands) {
    final text = await readOperand(ctx, 'cat', op);
    if (text == null) {
      status = 1;
      continue;
    }
    if (plain) {
      ctx.stdout.write(text);
      continue;
    }
    for (final raw in splitLinesKeep(text)) {
      final hasNl = raw.endsWith('\n');
      final line = hasNl ? raw.substring(0, raw.length - 1) : raw;
      final blank = line.isEmpty;
      if (squeeze && blank && prevBlank) continue;
      prevBlank = blank;
      final b = StringBuffer();
      if (nonblank ? !blank : number) b.write('${(++lineNo).toString().padLeft(6)}\t');
      b.write(line);
      if (ends && hasNl) b.write(r'$');
      if (hasNl) b.write('\n');
      ctx.stdout.write(b);
    }
  }
  return status;
}

Future<int> _headTail(ShellContext ctx, List<String> args, {required bool head}) async {
  final name = head ? 'head' : 'tail';
  final o = getopt(
    numericShorthand(args, plus: !head),
    flags: 'qvfFzr',
    valued: 'nc',
    long: {'lines': 'n', 'bytes': 'c', 'quiet': 'q', 'silent': 'q', 'verbose': 'v', 'follow': 'f'},
    longValued: {'n', 'c'},
  );
  if (!head && (o.has('f') || o.has('F'))) {
    ctx.stderr.writeln('tail: following is not supported in the sandbox; printing once');
  }
  final bytesMode = o.has('c');
  final spec = (bytesMode ? o.value('c') : o.value('n')) ?? '10';
  final fromStart = spec.startsWith('+');
  final allBut = spec.startsWith('-');
  final count = int.tryParse(spec.replaceFirst(RegExp(r'^[+-]'), ''));
  if (count == null) throw CommandError("invalid number of ${bytesMode ? 'bytes' : 'lines'}: '$spec'");
  final files = o.operands.isEmpty ? ['-'] : o.operands;
  final headers = o.has('v') || (files.length > 1 && !o.has('q'));
  var status = 0;
  var first = true;
  for (final op in files) {
    final text = await readOperand(ctx, name, op);
    if (text == null) {
      status = 1;
      continue;
    }
    if (headers) {
      ctx.stdout.write('${first ? '' : '\n'}==> ${op == '-' ? 'standard input' : op} <==\n');
    }
    first = false;
    final List<Object> units = bytesMode ? utf8.encode(text) : splitLinesKeep(text);
    final n = units.length;
    int start;
    int end;
    if (head) {
      start = 0;
      end = allBut ? math.max(0, n - count) : math.min(n, count);
    } else {
      end = n;
      start = fromStart ? math.min(n, math.max(0, count - 1)) : math.max(0, n - count);
    }
    if (bytesMode) {
      ctx.stdout.write(utf8.decode((units as List<int>).sublist(start, end), allowMalformed: true));
    } else {
      ctx.stdout.write((units as List<String>).sublist(start, end).join());
    }
  }
  return status;
}

Future<int> _head(ShellContext ctx, List<String> args) => _headTail(ctx, args, head: true);

Future<int> _tail(ShellContext ctx, List<String> args) => _headTail(ctx, args, head: false);

Future<int> _wc(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'lwcmL',
    long: {'lines': 'l', 'words': 'w', 'bytes': 'c', 'chars': 'm', 'max-line-length': 'L'},
  );
  var cols = [
    for (final c in 'lwmcL'.split(''))
      if (o.has(c)) c,
  ];
  if (cols.isEmpty) cols = ['l', 'w', 'c'];
  final rows = <(List<int>, String?)>[];
  var status = 0;
  List<int> count(String text) => [
    for (final c in cols)
      switch (c) {
        'l' => '\n'.allMatches(text).length,
        'w' => RegExp(r'\S+').allMatches(text).length,
        'm' => text.runes.length,
        'c' => utf8.encode(text).length,
        _ => text.split('\n').fold<int>(0, (m, l) => math.max(m, l.length)),
      },
  ];
  if (o.operands.isEmpty) {
    rows.add((count(ctx.stdin), null));
  } else {
    for (final op in o.operands) {
      final text = await readOperand(ctx, 'wc', op);
      if (text == null) {
        status = 1;
        continue;
      }
      rows.add((count(text), op));
    }
    if (o.operands.length > 1) {
      rows.add((
        [
          for (var i = 0; i < cols.length; i++)
            cols[i] == 'L'
                ? rows.fold<int>(0, (m, r) => math.max(m, r.$1[i]))
                : rows.fold<int>(0, (s, r) => s + r.$1[i]),
        ],
        'total',
      ));
    }
  }
  final single = cols.length == 1 && rows.length == 1;
  final width = single ? 0 : rows.expand((r) => r.$1).fold<int>(1, (w, v) => math.max(w, '$v'.length));
  for (final (nums, name) in rows) {
    final line = nums.map((v) => '$v'.padLeft(width)).join(' ');
    ctx.stdout.writeln(name == null ? line : '$line $name');
  }
  return status;
}

class _SortKey {
  _SortKey(this.startField, this.startChar, this.endField, this.endChar, this.opts);
  final int startField;
  final int startChar;
  final int? endField;
  final int? endChar;
  final String opts;
}

_SortKey _parseKey(String spec) {
  final m = RegExp(r'^(\d+)(?:\.(\d+))?([bdfgihnrMV]*)(?:,(\d+)(?:\.(\d+))?([bdfgihnrMV]*))?$').firstMatch(spec);
  if (m == null || int.parse(m[1]!) < 1) throw CommandError('invalid field specification \'$spec\'', 2);
  return _SortKey(
    int.parse(m[1]!),
    int.tryParse(m[2] ?? '') ?? 1,
    int.tryParse(m[4] ?? ''),
    int.tryParse(m[5] ?? ''),
    '${m[3] ?? ''}${m[6] ?? ''}',
  );
}

final _numPrefix = RegExp(r'^\s*([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)');

double _leadingNumber(String s) => double.tryParse(_numPrefix.firstMatch(s)?.group(1) ?? '') ?? 0;

double _humanNumber(String s) {
  final m = RegExp(r'^\s*([-+]?\d+\.?\d*)([KMGTPE]?)', caseSensitive: false).firstMatch(s);
  if (m == null) return 0;
  const units = 'KMGTPE';
  final u = m[2]!.toUpperCase();
  return double.parse(m[1]!) * math.pow(1024, u.isEmpty ? 0 : units.indexOf(u) + 1);
}

int _versionCompare(String a, String b) {
  final re = RegExp(r'\d+|\D+');
  final pa = re.allMatches(a).map((m) => m[0]!).toList();
  final pb = re.allMatches(b).map((m) => m[0]!).toList();
  for (var i = 0; i < math.min(pa.length, pb.length); i++) {
    final x = int.tryParse(pa[i]);
    final y = int.tryParse(pb[i]);
    final c = x != null && y != null ? x.compareTo(y) : pa[i].compareTo(pb[i]);
    if (c != 0) return c;
  }
  return pa.length.compareTo(pb.length);
}

Future<int> _sort(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'rnufbsVhgdcCRMz',
    valued: 'ktoST',
    long: {
      'reverse': 'r',
      'numeric-sort': 'n',
      'unique': 'u',
      'ignore-case': 'f',
      'ignore-leading-blanks': 'b',
      'stable': 's',
      'version-sort': 'V',
      'human-numeric-sort': 'h',
      'general-numeric-sort': 'g',
      'dictionary-order': 'd',
      'check': 'c',
      'key': 'k',
      'field-separator': 't',
      'output': 'o',
      'random-sort': 'R',
    },
    longValued: {'k', 't', 'o'},
  );
  final sep = o.value('t');
  if (sep != null && sep.length != 1) throw const CommandError('multi-character tab', 2);
  final keys = o.values('k').map(_parseKey).toList();
  final global = [
    for (final c in 'nfbVhgdrM'.split(''))
      if (o.has(c)) c,
  ].join();
  final (text, failed) = await readInputs(ctx, 'sort', o.operands);
  if (failed) return 2;
  final lines = splitLines(text);

  List<String> fields(String line) {
    if (sep != null) return line.split(sep);
    return RegExp(r'\s*\S+').allMatches(line).map((m) => m[0]!).toList();
  }

  String extract(String line, _SortKey k) {
    final fs = fields(line);
    if (k.startField > fs.length) return '';
    final end = math.min(k.endField ?? fs.length, fs.length);
    if (end < k.startField) return '';
    final joined = fs.sublist(k.startField - 1, end).join(sep ?? '');
    final first = fs[k.startField - 1];
    final skip = sep == null ? first.length - first.trimLeft().length : 0;
    var from = math.min(joined.length, skip + k.startChar - 1);
    if (sep == null && k.startChar == 1) from = 0;
    var to = joined.length;
    if (k.endChar != null && k.endField != null) {
      final before =
          fs.sublist(k.startField - 1, end - 1).join(sep ?? '').length + (end > k.startField && sep != null ? 1 : 0);
      to = math.min(joined.length, before + k.endChar!);
    }
    return to <= from ? '' : joined.substring(from, to);
  }

  int compareBy(String a, String b, String opts) {
    var x = a;
    var y = b;
    if (opts.contains('b') || sep == null) {
      x = x.trimLeft();
      y = y.trimLeft();
    }
    if (opts.contains('d')) {
      x = x.replaceAll(RegExp(r'[^A-Za-z0-9\s]'), '');
      y = y.replaceAll(RegExp(r'[^A-Za-z0-9\s]'), '');
    }
    if (opts.contains('f')) {
      x = x.toUpperCase();
      y = y.toUpperCase();
    }
    final c = opts.contains('n') || opts.contains('g')
        ? _leadingNumber(x).compareTo(_leadingNumber(y))
        : opts.contains('h')
        ? _humanNumber(x).compareTo(_humanNumber(y))
        : opts.contains('V')
        ? _versionCompare(x, y)
        : x.compareTo(y);
    return opts.contains('r') ? -c : c;
  }

  int compareKeys(String a, String b) {
    if (keys.isEmpty) {
      return compareBy(a, b, global.replaceAll('r', ''));
    }
    for (final k in keys) {
      final opts = k.opts.isEmpty ? global.replaceAll('r', '') : k.opts;
      final c = compareBy(extract(a, k), extract(b, k), opts);
      if (c != 0) return c;
    }
    return 0;
  }

  int full(String a, String b) {
    var c = compareKeys(a, b);
    if (c == 0 && !o.has('s') && !o.has('u') && (keys.isNotEmpty || global.replaceAll('r', '').isNotEmpty)) {
      c = a.compareTo(b);
    }
    return o.has('r') ? -c : c;
  }

  if (o.has('c') || o.has('C')) {
    for (var i = 1; i < lines.length; i++) {
      final c = full(lines[i - 1], lines[i]);
      if (c > 0 || (o.has('u') && c == 0)) {
        if (o.has('c')) {
          ctx.stderr.writeln('sort: ${o.operands.isEmpty ? '-' : o.operands.first}:${i + 1}: disorder: ${lines[i]}');
        }
        return 1;
      }
    }
    return 0;
  }

  final order = List<int>.generate(lines.length, (i) => i);
  order.sort((i, j) {
    final c = full(lines[i], lines[j]);
    return c != 0 ? c : i.compareTo(j);
  });
  var sorted = [for (final i in order) lines[i]];
  if (o.has('u')) {
    final out = <String>[];
    for (final l in sorted) {
      if (out.isEmpty || compareKeys(out.last, l) != 0) out.add(l);
    }
    sorted = out;
  }
  final result = StringBuffer();
  writeLines(result, sorted);
  final output = o.value('o');
  if (output != null) {
    await ctx.fs.writeText(ctx.resolve(output), result.toString());
  } else {
    ctx.stdout.write(result);
  }
  return 0;
}

Future<int> _uniq(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'cdui',
    valued: 'fsw',
    long: {
      'count': 'c',
      'repeated': 'd',
      'unique': 'u',
      'ignore-case': 'i',
      'skip-fields': 'f',
      'skip-chars': 's',
      'check-chars': 'w',
    },
    longValued: {'f', 's', 'w'},
  );
  final input = o.operands.isEmpty ? '-' : o.operands.first;
  final text = await readOperand(ctx, 'uniq', input);
  if (text == null) return 1;
  final skipFields = o.has('f') ? parseCount(o.value('f'), 'number of fields to skip') : 0;
  final skipChars = o.has('s') ? parseCount(o.value('s'), 'number of bytes to skip') : 0;
  final check = o.has('w') ? parseCount(o.value('w'), 'number of bytes to compare') : null;
  String key(String l) {
    var k = l;
    if (skipFields > 0) {
      final m = RegExp('^(?:\\s*\\S+){$skipFields}').firstMatch(k);
      k = m == null ? '' : k.substring(m.end);
    }
    k = skipChars >= k.length ? '' : k.substring(skipChars);
    if (check != null && k.length > check) k = k.substring(0, check);
    return o.has('i') ? k.toLowerCase() : k;
  }

  final out = StringBuffer();
  final lines = splitLines(text);
  var i = 0;
  while (i < lines.length) {
    var j = i + 1;
    final k = key(lines[i]);
    while (j < lines.length && key(lines[j]) == k) {
      j++;
    }
    final n = j - i;
    if ((!o.has('d') || n > 1) && (!o.has('u') || n == 1)) {
      out.writeln(o.has('c') ? '${n.toString().padLeft(7)} ${lines[i]}' : lines[i]);
    }
    i = j;
  }
  if (o.operands.length > 1) {
    await ctx.fs.writeText(ctx.resolve(o.operands[1]), out.toString());
  } else {
    ctx.stdout.write(out);
  }
  return 0;
}

List<(int, int?)> _parseList(String spec, String what) {
  final out = <(int, int?)>[];
  for (final part in spec.split(',')) {
    final m = RegExp(r'^(\d*)(-?)(\d*)$').firstMatch(part.trim());
    if (m == null || (m[1]!.isEmpty && m[3]!.isEmpty)) throw CommandError("invalid $what list: '$spec'");
    final a = m[1]!.isEmpty ? 1 : int.parse(m[1]!);
    final b = m[2]!.isEmpty ? a : (m[3]!.isEmpty ? null : int.parse(m[3]!));
    if (a < 1) throw CommandError('${what}s are numbered from 1');
    out.add((a, b));
  }
  return out;
}

bool _inList(List<(int, int?)> list, int n) => list.any((r) => n >= r.$1 && (r.$2 == null || n <= r.$2!));

Future<int> _cut(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'snz',
    valued: 'dfcb',
    long: {
      'delimiter': 'd',
      'fields': 'f',
      'characters': 'c',
      'bytes': 'b',
      'only-delimited': 's',
      'output-delimiter': 'O',
      'complement': 'C',
    },
    longValued: {'d', 'f', 'c', 'b', 'O'},
  );
  final fieldSpec = o.value('f');
  final charSpec = o.value('c') ?? o.value('b');
  if ((fieldSpec == null) == (charSpec == null)) {
    throw const CommandError('you must specify a list of bytes, characters, or fields');
  }
  final delim = o.value('d') ?? '\t';
  if (delim.length != 1) throw const CommandError('the delimiter must be a single character');
  final list = _parseList(fieldSpec ?? charSpec!, fieldSpec != null ? 'field' : 'byte/character position');
  final complement = o.has('C');
  final outDelim = o.value('O') ?? (fieldSpec != null ? delim : '');
  final (text, failed) = await readInputs(ctx, 'cut', o.operands);
  for (final line in splitLines(text)) {
    if (fieldSpec != null) {
      if (!line.contains(delim)) {
        if (!o.has('s')) ctx.stdout.writeln(line);
        continue;
      }
      final fs = line.split(delim);
      final picked = [
        for (var i = 0; i < fs.length; i++)
          if (_inList(list, i + 1) != complement) fs[i],
      ];
      ctx.stdout.writeln(picked.join(outDelim));
    } else {
      final chars = line.split('');
      final picked = [
        for (var i = 0; i < chars.length; i++)
          if (_inList(list, i + 1) != complement) chars[i],
      ];
      ctx.stdout.writeln(picked.join(outDelim));
    }
  }
  return failed ? 1 : 0;
}

List<int> _trSet(String spec) {
  final (decoded, _) = decodeEscapes(spec.replaceAll(r'\-', '\u0000DASH'), mode: EscapeMode.printf);
  final s = decoded.replaceAll('\u0000DASH', '\u0000-');
  final out = <int>[];
  final runes = s.runes.toList();
  var i = 0;
  while (i < runes.length) {
    final rest = String.fromCharCodes(runes.sublist(i));
    final cls = RegExp(r'^\[:([a-z]+):\]').firstMatch(rest);
    if (cls != null) {
      final body = posixClass(cls[1]!);
      final re = RegExp('[$body]');
      for (var c = 0; c < 128; c++) {
        if (re.hasMatch(String.fromCharCode(c))) out.add(c);
      }
      i += cls[0]!.length;
      continue;
    }
    if (runes[i] == 0 && i + 1 < runes.length && runes[i + 1] == 0x2d) {
      out.add(0x2d);
      i += 2;
      continue;
    }
    if (i + 2 < runes.length && runes[i + 1] == 0x2d) {
      final a = runes[i];
      final b = runes[i + 2];
      if (b < a) {
        throw CommandError(
          "range-endpoints of '${String.fromCharCode(a)}-${String.fromCharCode(b)}' are in reverse collating sequence order",
        );
      }
      for (var c = a; c <= b; c++) {
        out.add(c);
      }
      i += 3;
      continue;
    }
    out.add(runes[i]);
    i++;
  }
  return out;
}

Future<int> _tr(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'cdsCt', long: {'delete': 'd', 'squeeze-repeats': 's', 'complement': 'c'});
  final complement = o.has('c') || o.has('C');
  final delete = o.has('d');
  final squeeze = o.has('s');
  if (o.operands.isEmpty) throw const CommandError('missing operand');
  final set1 = _trSet(o.operands[0]).toSet();
  final set2 = o.operands.length > 1 ? _trSet(o.operands[1]) : <int>[];
  if (!delete && !squeeze && set2.isEmpty) throw CommandError("missing operand after '${o.operands[0]}'");
  bool inSet1(int c) => set1.contains(c) != complement;
  final list1 = _trSet(o.operands[0]);
  final map = <int, int>{};
  if (!delete && set2.isNotEmpty && !complement) {
    for (var i = 0; i < list1.length; i++) {
      map[list1[i]] = set2[math.min(i, set2.length - 1)];
    }
  }
  final squeezeSet = (delete || set2.isEmpty) ? null : set2.toSet();
  final out = StringBuffer();
  int? last;
  for (final c in ctx.stdin.runes) {
    if (delete && inSet1(c)) continue;
    var r = c;
    if (!delete && set2.isNotEmpty) {
      if (complement) {
        if (inSet1(c)) r = set2.last;
      } else {
        r = map[c] ?? c;
      }
    }
    if (squeeze) {
      final sq = squeezeSet ?? (delete ? set2.toSet() : null);
      final inSq = sq != null ? sq.contains(r) : inSet1(r);
      if (inSq && last == r) continue;
    }
    out.writeCharCode(r);
    last = r;
  }
  ctx.stdout.write(out);
  return 0;
}

Future<int> _tee(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'aip', long: {'append': 'a', 'ignore-interrupts': 'i'});
  ctx.stdout.write(ctx.stdin);
  var status = 0;
  for (final op in o.operands) {
    if (op == '/dev/null') continue;
    if (op == '/dev/stderr') {
      ctx.stderr.write(ctx.stdin);
      continue;
    }
    final path = ctx.resolve(op);
    final st = await ctx.fs.stat(path);
    if ((st?.isDir ?? false) || path.isEmpty || !await parentExists(ctx.fs, path)) {
      ctx.stderr.writeln('tee: $op: ${(st?.isDir ?? path.isEmpty) ? 'Is a directory' : 'No such file or directory'}');
      status = 1;
      continue;
    }
    final prefix = o.has('a') ? await ctx.fs.readText(path) ?? '' : '';
    await ctx.fs.writeText(path, '$prefix${ctx.stdin}');
  }
  return status;
}

Future<int> _seq(ShellContext ctx, List<String> args) async {
  var sep = '\n';
  var equalWidth = false;
  String? format;
  final nums = <String>[];
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (RegExp(r'^-?\d*\.?\d+$').hasMatch(a)) {
      nums.add(a);
    } else if (a == '-w' || a == '--equal-width') {
      equalWidth = true;
    } else if (a == '-s' && i + 1 < args.length) {
      sep = decodeEscapes(args[++i], mode: EscapeMode.printf).$1;
    } else if (a.startsWith('-s') && a.length > 2) {
      sep = decodeEscapes(a.substring(2), mode: EscapeMode.printf).$1;
    } else if (a == '-f' && i + 1 < args.length) {
      format = args[++i];
    } else {
      throw CommandError("invalid floating point argument: '$a'");
    }
  }
  if (nums.isEmpty || nums.length > 3) throw const CommandError('missing operand');
  final first = nums.length > 1 ? double.parse(nums[0]) : 1.0;
  final step = nums.length == 3 ? double.parse(nums[1]) : 1.0;
  final last = double.parse(nums.last);
  if (step == 0) throw const CommandError("invalid Zero increment value: '0'");
  final decimals = nums.map((n) => n.contains('.') ? n.length - n.indexOf('.') - 1 : 0).reduce(math.max);
  String fmt(double v) {
    if (format != null) return formatPrintf(format, [v.toString()]).$1;
    return decimals > 0 ? v.toStringAsFixed(decimals) : v.round().toString();
  }

  final values = <String>[];
  for (var i = 0; ; i++) {
    final v = first + i * step;
    if (step > 0 ? v > last + 1e-9 : v < last - 1e-9) break;
    values.add(fmt(v));
    if (i % 10000 == 0 && ctx.cancelled) break;
    if (values.length >= 1000000) break;
  }
  if (equalWidth) {
    final w = values.fold<int>(0, (m, v) => math.max(m, v.length));
    for (var i = 0; i < values.length; i++) {
      final v = values[i];
      values[i] = v.startsWith('-') ? '-${v.substring(1).padLeft(w - 1, '0')}' : v.padLeft(w, '0');
    }
  }
  if (values.isNotEmpty) ctx.stdout.write('${values.join(sep)}\n');
  return 0;
}

Future<int> _rev(ShellContext ctx, List<String> args) async {
  final (text, failed) = await readInputs(ctx, 'rev', args);
  for (final l in splitLines(text)) {
    ctx.stdout.writeln(String.fromCharCodes(l.runes.toList().reversed));
  }
  return failed ? 1 : 0;
}

Future<int> _tac(ShellContext ctx, List<String> args) async {
  final (text, failed) = await readInputs(ctx, 'tac', args);
  writeLines(ctx.stdout, splitLines(text).reversed);
  return failed ? 1 : 0;
}

Future<int> _nl(ShellContext ctx, List<String> args) async {
  final o = getopt(args, valued: 'bwsv', long: {'body-numbering': 'b'}, longValued: {'b'});
  final all = o.value('b') == 'a';
  final width = o.has('w') ? parseCount(o.value('w'), 'line number field width') : 6;
  final sep = o.value('s') ?? '\t';
  var n = o.has('v') ? parseCount(o.value('v'), 'starting line number') : 1;
  final (text, failed) = await readInputs(ctx, 'nl', o.operands);
  for (final l in splitLines(text)) {
    if (l.isEmpty && !all) {
      ctx.stdout.writeln();
    } else {
      ctx.stdout.writeln('${(n++).toString().padLeft(width)}$sep$l');
    }
  }
  return failed ? 1 : 0;
}
