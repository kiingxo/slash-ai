/// A practical `.gitignore` matcher: comments, negation, directory-only
/// patterns, anchoring, `*`, `**` and `?`. Patterns from nested ignore
/// files are scoped to their directory.
library;

class _Rule {
  _Rule(this.base, this.regex, {required this.negate, required this.dirOnly});

  final String base;
  final RegExp regex;
  final bool negate;
  final bool dirOnly;
}

class GitIgnore {
  GitIgnore([Iterable<String> defaults = alwaysIgnored]) {
    for (final d in defaults) {
      add('', d);
    }
  }

  /// Never part of a change, whatever the repo says.
  static const alwaysIgnored = ['.git/', '.slash/', '.DS_Store'];

  final List<_Rule> _rules = [];

  /// Adds the rules of an ignore file located in directory [base].
  void addFile(String base, String content) {
    for (final line in content.split('\n')) {
      add(base, line);
    }
  }

  void add(String base, String raw) {
    var line = raw.replaceAll('\r', '');
    if (line.trim().isEmpty || line.startsWith('#')) return;
    line = line.trimRight();
    var negate = false;
    if (line.startsWith('!')) {
      negate = true;
      line = line.substring(1);
    } else if (line.startsWith(r'\!') || line.startsWith(r'\#')) {
      line = line.substring(1);
    }
    var dirOnly = false;
    if (line.endsWith('/')) {
      dirOnly = true;
      line = line.substring(0, line.length - 1);
    }
    if (line.isEmpty) return;
    final anchored = line.contains('/');
    if (line.startsWith('/')) line = line.substring(1);
    final body = _glob(line);
    final pattern = anchored ? '^$body\$' : '^(?:.*/)?$body\$';
    _rules.add(_Rule(base, RegExp(pattern), negate: negate, dirOnly: dirOnly));
  }

  static String _glob(String g) {
    final b = StringBuffer();
    for (var i = 0; i < g.length; i++) {
      final c = g[i];
      if (c == '*') {
        if (i + 1 < g.length && g[i + 1] == '*') {
          i++;
          if (i + 1 < g.length && g[i + 1] == '/') {
            i++;
            b.write('(?:.*/)?');
          } else {
            b.write('.*');
          }
        } else {
          b.write('[^/]*');
        }
      } else if (c == '?') {
        b.write('[^/]');
      } else if (c == '[') {
        final end = g.indexOf(']', i + 1);
        if (end < 0) {
          b.write(r'\[');
        } else {
          var set = g.substring(i + 1, end);
          if (set.startsWith('!')) set = '^${set.substring(1)}';
          b.write('[$set]');
          i = end;
        }
      } else if (c == r'\' && i + 1 < g.length) {
        b.write(RegExp.escape(g[++i]));
      } else {
        b.write(RegExp.escape(c));
      }
    }
    return b.toString();
  }

  /// Whether [path] (workspace-relative) is ignored. A path inside an
  /// ignored directory is ignored too.
  bool ignores(String path, {bool isDir = false}) {
    final parts = path.split('/');
    for (var i = 1; i <= parts.length; i++) {
      final prefix = parts.take(i).join('/');
      final dir = i < parts.length || isDir;
      if (_match(prefix, dir)) return true;
    }
    return false;
  }

  bool _match(String path, bool isDir) {
    bool? result;
    for (final r in _rules) {
      if (r.dirOnly && !isDir) continue;
      if (r.base.isNotEmpty && !path.startsWith('${r.base}/')) continue;
      final rel = r.base.isEmpty ? path : path.substring(r.base.length + 1);
      if (r.regex.hasMatch(rel)) result = !r.negate;
    }
    return result ?? false;
  }
}
