/// Glob patterns (`*`, `?`, `[...]`, `**`) and brace expansion.
library;

import '../vfs.dart';
import 'regex.dart';

/// Whether [s] holds an unescaped glob metacharacter.
bool hasGlobMeta(String s) {
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == r'\') {
      i++;
    } else if (c == '*' || c == '?' || c == '[') {
      return true;
    }
  }
  return false;
}

/// Escapes glob metacharacters so [s] matches only itself.
String escapeGlob(String s) => s.replaceAllMapped(RegExp(r'[*?\[\]\\]'), (m) => '\\${m[0]}');

/// Removes the backslash escapes added by [escapeGlob].
String unescapeGlob(String s) => s.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!);

/// Regex source for a glob. In [pathMode] `*` and `?` stop at `/` and `**`
/// crosses directories.
String globToRegexSource(String p, {bool pathMode = false}) {
  final b = StringBuffer();
  for (var i = 0; i < p.length; i++) {
    final c = p[i];
    switch (c) {
      case r'\':
        if (i + 1 < p.length) {
          b.write(RegExp.escape(p[++i]));
        } else {
          b.write(r'\\');
        }
      case '*':
        if (pathMode && i + 1 < p.length && p[i + 1] == '*') {
          while (i + 1 < p.length && p[i + 1] == '*') {
            i++;
          }
          if (i + 1 < p.length && p[i + 1] == '/') {
            i++;
            b.write('(?:.*/)?');
          } else {
            b.write('.*');
          }
        } else {
          b.write(pathMode ? '[^/]*' : '.*');
        }
      case '?':
        b.write(pathMode ? '[^/]' : '.');
      case '[':
        var j = i + 1;
        if (j < p.length && (p[j] == '!' || p[j] == '^')) j++;
        if (j < p.length && p[j] == ']') j++;
        while (j < p.length && p[j] != ']') {
          j++;
        }
        if (j >= p.length) {
          b.write(r'\[');
          break;
        }
        final body = p.substring(i + 1, j);
        final out = StringBuffer('[');
        var k = 0;
        if (body.startsWith('!') || body.startsWith('^')) {
          out.write('^');
          k = 1;
        }
        while (k < body.length) {
          if (body.startsWith('[:', k)) {
            final end = body.indexOf(':]', k + 2);
            if (end > 0) {
              out.write(posixClass(body.substring(k + 2, end)));
              k = end + 2;
              continue;
            }
          }
          final ch = body[k];
          if (ch == r'\' && k + 1 < body.length) {
            out.write(RegExp.escape(body[k + 1]));
            k += 2;
            continue;
          }
          out.write(ch == '[' || ch == ']' ? '\\$ch' : ch);
          k++;
        }
        out.write(']');
        b.write(out);
        i = j;
      default:
        b.write(RegExp.escape(c));
    }
  }
  return b.toString();
}

final Map<String, RegExp> _cache = {};

/// An anchored [RegExp] for the glob [pattern].
RegExp globRegExp(String pattern, {bool caseInsensitive = false, bool pathMode = false}) {
  final key = '${caseInsensitive ? 'i' : 's'}${pathMode ? 'p' : 'n'}$pattern';
  if (_cache.length > 512) _cache.clear();
  return _cache[key] ??= RegExp(
    '^${globToRegexSource(pattern, pathMode: pathMode)}\$',
    caseSensitive: !caseInsensitive,
    dotAll: true,
  );
}

/// Whether [text] matches the glob [pattern] entirely.
bool globMatch(String pattern, String text, {bool caseInsensitive = false, bool pathMode = false}) =>
    globRegExp(pattern, caseInsensitive: caseInsensitive, pathMode: pathMode).hasMatch(text);

String _join(String display, String name) {
  if (display.isEmpty) return name;
  return display.endsWith('/') ? '$display$name' : '$display/$name';
}

/// Expands the path glob [pattern] against [fs], relative to [cwd]. Results
/// keep the pattern's spelling (`./src/*.dart` gives `./src/a.dart`), sorted.
/// Returns an empty list when nothing matches.
Future<List<String>> expandGlob(Vfs fs, String cwd, String pattern) async {
  var pat = pattern;
  final absolute = pat.startsWith('/');
  var dirsOnly = false;
  if (pat.length > 1 && pat.endsWith('/')) {
    dirsOnly = true;
    pat = pat.substring(0, pat.length - 1);
  }
  final segs = pat.split('/').where((s) => s.isNotEmpty).toList();
  var cur = <(String, String)>[(absolute ? '' : cwd, absolute ? '/' : '')];
  for (var i = 0; i < segs.length; i++) {
    final seg = segs[i];
    final last = i == segs.length - 1;
    final next = <(String, String)>[];
    if (seg == '**') {
      for (final (vp, dp) in cur) {
        if (!last) next.add((vp, dp));
        final st = await fs.stat(vp);
        if (st == null || !st.isDir) continue;
        await for (final e in fs.walk(vp, skip: (p) => VfsPath.basename(p).startsWith('.'))) {
          if (e.name.startsWith('.') || (!last && !e.isDir)) continue;
          next.add((e.path, _join(dp, vp.isEmpty ? e.path : e.path.substring(vp.length + 1))));
        }
      }
    } else if (!hasGlobMeta(seg)) {
      final lit = unescapeGlob(seg);
      for (final (vp, dp) in cur) {
        next.add((VfsPath.resolve(vp, lit), _join(dp, lit)));
      }
    } else {
      final re = globRegExp(seg);
      final showHidden = seg.startsWith('.') || seg.startsWith(r'\.');
      for (final (vp, dp) in cur) {
        final List<VfsStat> entries;
        try {
          entries = await fs.list(vp);
        } on Exception {
          continue;
        }
        for (final e in entries) {
          if ((e.name.startsWith('.') && !showHidden) || (!last && !e.isDir)) continue;
          if (re.hasMatch(e.name)) next.add((e.path, _join(dp, e.name)));
        }
      }
    }
    cur = next;
    if (cur.isEmpty) return const [];
  }
  final out = <String>{};
  for (final (vp, dp) in cur) {
    final st = await fs.stat(vp);
    if (st == null || (dirsOnly && !st.isDir)) continue;
    out.add(dirsOnly ? '$dp/' : dp);
  }
  return out.toList()..sort();
}

/// Bash brace expansion of a plain string: `a{b,c}d` and `{1..3}`.
List<String> braceExpand(String s) {
  var from = 0;
  while (true) {
    final open = s.indexOf('{', from);
    if (open < 0) return [s];
    var depth = 0;
    var close = -1;
    final commas = <int>[];
    for (var j = open; j < s.length; j++) {
      final c = s[j];
      if (c == '{') {
        depth++;
      } else if (c == '}') {
        if (--depth == 0) {
          close = j;
          break;
        }
      } else if (c == ',' && depth == 1) {
        commas.add(j);
      }
    }
    if (close < 0) return [s];
    List<String>? alts;
    if (commas.isNotEmpty) {
      alts = [];
      var st = open + 1;
      for (final c in [...commas, close]) {
        alts.add(s.substring(st, c));
        st = c + 1;
      }
    } else {
      alts = _braceSequence(s.substring(open + 1, close));
    }
    if (alts == null) {
      from = open + 1;
      continue;
    }
    final pre = s.substring(0, open);
    final post = s.substring(close + 1);
    return [for (final a in alts) ...braceExpand('$pre$a$post')];
  }
}

List<String>? _braceSequence(String body) {
  final n = RegExp(r'^(-?\d+)\.\.(-?\d+)(?:\.\.(-?\d+))?$').firstMatch(body);
  if (n != null) {
    final a = int.parse(n[1]!);
    final b = int.parse(n[2]!);
    var step = n[3] == null ? 1 : int.parse(n[3]!).abs();
    if (step == 0) step = 1;
    final pad =
        (n[1]!.length > 1 && n[1]!.replaceFirst('-', '').startsWith('0')) ||
        (n[2]!.length > 1 && n[2]!.replaceFirst('-', '').startsWith('0'));
    final width = pad ? [n[1]!.length, n[2]!.length].reduce((x, y) => x > y ? x : y) : 0;
    final out = <String>[];
    for (var v = a; a <= b ? v <= b : v >= b; v += a <= b ? step : -step) {
      out.add(pad ? v.toString().padLeft(width, '0') : '$v');
      if (out.length > 100000) break;
    }
    return out;
  }
  final l = RegExp(r'^([a-zA-Z])\.\.([a-zA-Z])$').firstMatch(body);
  if (l != null) {
    final a = l[1]!.codeUnitAt(0);
    final b = l[2]!.codeUnitAt(0);
    return [for (var v = a; a <= b ? v <= b : v >= b; v += a <= b ? 1 : -1) String.fromCharCode(v)];
  }
  return null;
}
