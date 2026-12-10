/// `grep` and `rg`: line search over files, directories and stdin.
library;

import 'dart:convert';
import 'dart:math' as math;

import '../../vfs.dart';
import '../context.dart';
import '../glob.dart';
import '../regex.dart';
import 'common.dart';

/// The search builtins by name.
Map<String, ShellCommand> grepCommands() => {
  'grep': (ctx, args) => _grep(ctx, args, 'grep'),
  'egrep': (ctx, args) => _grep(ctx, ['-E', ...args], 'egrep'),
  'fgrep': (ctx, args) => _grep(ctx, ['-F', ...args], 'fgrep'),
  'rg': _rg,
};

/// A minimal `.gitignore` matcher for the workspace root.
class GitIgnore {
  GitIgnore(String text) {
    for (var line in const LineSplitter().convert(text)) {
      line = line.trimRight();
      if (line.isEmpty || line.startsWith('#')) continue;
      final negate = line.startsWith('!');
      if (negate) line = line.substring(1);
      final dirOnly = line.endsWith('/');
      if (dirOnly) line = line.replaceFirst(RegExp(r'/+$'), '');
      final anchored = line.contains('/');
      line = line.replaceFirst(RegExp(r'^/+'), '');
      if (line.isEmpty) continue;
      _rules.add((globRegExp(line, pathMode: true), negate, dirOnly, anchored));
    }
  }

  final List<(RegExp, bool, bool, bool)> _rules = [];

  /// Whether the workspace-relative [path] is ignored.
  bool ignores(String path, {required bool isDir}) {
    var ignored = false;
    for (final (re, negate, dirOnly, anchored) in _rules) {
      if (dirOnly && !isDir) continue;
      if (re.hasMatch(anchored ? path : VfsPath.basename(path))) ignored = !negate;
    }
    return ignored;
  }
}

/// Settings for one grep/rg search.
class _Search {
  final patterns = <String>[];
  RegexFlavor flavor = RegexFlavor.basic;
  bool ignoreCase = false;
  bool invert = false;
  bool word = false;
  bool line = false;
  bool count = false;
  bool filesWithMatches = false;
  bool filesWithout = false;
  bool onlyMatching = false;
  bool quiet = false;
  bool noMessages = false;
  bool lineNumbers = false;
  bool recursive = false;
  bool text = false;
  bool? withFilename;
  int? maxCount;
  int before = 0;
  int after = 0;

  /// Whether -A/-B/-C was given (even as 0), which turns on `--` separators.
  bool contextGiven = false;
  final include = <String>[];
  final exclude = <String>[];
  final excludeDir = <String>[];

  // ripgrep behaviour
  bool rg = false;
  bool hidden = false;
  bool noIgnore = false;
  int? maxDepth;
  final globs = <String>[];
  final negGlobs = <String>[];
}

const _rgSkipDirs = {'.git', 'node_modules', 'build', '.dart_tool'};

const _rgTypes = {
  'dart': ['*.dart'],
  'js': ['*.js', '*.mjs', '*.cjs', '*.jsx'],
  'ts': ['*.ts', '*.tsx', '*.mts', '*.cts'],
  'py': ['*.py', '*.pyi'],
  'md': ['*.md', '*.markdown'],
  'markdown': ['*.md', '*.markdown'],
  'json': ['*.json'],
  'yaml': ['*.yaml', '*.yml'],
  'rust': ['*.rs'],
  'go': ['*.go'],
  'java': ['*.java'],
  'kotlin': ['*.kt', '*.kts'],
  'swift': ['*.swift'],
  'c': ['*.c', '*.h'],
  'cpp': ['*.cpp', '*.cc', '*.cxx', '*.hpp', '*.hh', '*.h'],
  'html': ['*.html', '*.htm'],
  'css': ['*.css', '*.scss', '*.sass'],
  'sh': ['*.sh', '*.bash', '*.zsh'],
  'toml': ['*.toml'],
  'xml': ['*.xml'],
  'txt': ['*.txt'],
  'ruby': ['*.rb'],
  'php': ['*.php'],
  'sql': ['*.sql'],
};

Future<int> _grep(ShellContext ctx, List<String> args, String name) async {
  final pre = [for (final a in args) RegExp(r'^-\d+$').hasMatch(a) ? '-C${a.substring(1)}' : a];
  final o = getopt(
    pre,
    flags: 'rRnilLcvwxEFGPoqshHaIyZTUb',
    valued: 'eABCmfd',
    long: {
      'recursive': 'r',
      'dereference-recursive': 'R',
      'line-number': 'n',
      'ignore-case': 'i',
      'files-with-matches': 'l',
      'files-without-match': 'L',
      'count': 'c',
      'invert-match': 'v',
      'word-regexp': 'w',
      'line-regexp': 'x',
      'extended-regexp': 'E',
      'fixed-strings': 'F',
      'basic-regexp': 'G',
      'perl-regexp': 'P',
      'only-matching': 'o',
      'quiet': 'q',
      'silent': 'q',
      'no-messages': 's',
      'with-filename': 'H',
      'no-filename': 'h',
      'text': 'a',
      'include': 'include',
      'exclude': 'exclude',
      'exclude-dir': 'exclude-dir',
      'regexp': 'e',
      'file': 'f',
      'after-context': 'A',
      'before-context': 'B',
      'context': 'C',
      'max-count': 'm',
      'color': 'color',
      'colour': 'color',
      'binary-files': 'binary-files',
      'null': 'Z',
      'line-buffered': 'lb',
    },
    longValued: {'include', 'exclude', 'exclude-dir', 'e', 'f', 'A', 'B', 'C', 'm', 'binary-files'},
  );
  final s = _Search()
    ..recursive = o.has('r') || o.has('R')
    ..lineNumbers = o.has('n')
    ..ignoreCase = o.has('i') || o.has('y')
    ..filesWithMatches = o.has('l')
    ..filesWithout = o.has('L')
    ..count = o.has('c')
    ..invert = o.has('v')
    ..word = o.has('w')
    ..line = o.has('x')
    ..onlyMatching = o.has('o')
    ..quiet = o.has('q')
    ..noMessages = o.has('s')
    ..text = o.has('a') || o.value('binary-files') == 'text';
  if (o.has('H')) s.withFilename = true;
  if (o.has('h')) s.withFilename = false;
  for (final (k, _) in o.list) {
    if (k == 'E') s.flavor = RegexFlavor.extended;
    if (k == 'F') s.flavor = RegexFlavor.fixed;
    if (k == 'G') s.flavor = RegexFlavor.basic;
    if (k == 'P') s.flavor = RegexFlavor.perl;
  }
  if (o.has('m')) s.maxCount = parseCount(o.value('m'), 'max count');
  final ctxN = o.has('C') ? parseCount(o.value('C'), 'context length argument') : 0;
  s.contextGiven = o.has('A') || o.has('B') || o.has('C');
  s
    ..before = o.has('B') ? parseCount(o.value('B'), 'context length argument') : ctxN
    ..after = o.has('A') ? parseCount(o.value('A'), 'context length argument') : ctxN;
  s.include.addAll(o.values('include'));
  s.exclude.addAll(o.values('exclude'));
  s.excludeDir.addAll(o.values('exclude-dir'));
  var operands = o.operands;
  s.patterns.addAll(o.values('e'));
  for (final f in o.values('f')) {
    final t = await readOperand(ctx, name, f);
    if (t == null) return 2;
    s.patterns.addAll(splitLines(t));
  }
  if (!o.has('e') && !o.has('f')) {
    if (operands.isEmpty) {
      ctx.stderr.writeln("Usage: $name [OPTION]... PATTERNS [FILE]...\nTry '$name --help' for more information.");
      return 2;
    }
    s.patterns.add(operands.first);
    operands = operands.sublist(1);
  }
  return _run(ctx, s, operands, name);
}

Future<int> _rg(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'isSnNlcvwxFoqHIuLPUz.0',
    valued: 'egtTABCmEjdMr',
    long: {
      'ignore-case': 'i',
      'case-sensitive': 's',
      'smart-case': 'S',
      'line-number': 'n',
      'no-line-number': 'N',
      'files-with-matches': 'l',
      'files-without-match': 'files-without-match',
      'count': 'c',
      'invert-match': 'v',
      'word-regexp': 'w',
      'line-regexp': 'x',
      'fixed-strings': 'F',
      'only-matching': 'o',
      'quiet': 'q',
      'with-filename': 'H',
      'no-filename': 'I',
      'unrestricted': 'u',
      'follow': 'L',
      'pcre2': 'P',
      'regexp': 'e',
      'glob': 'g',
      'iglob': 'g',
      'type': 't',
      'type-not': 'T',
      'after-context': 'A',
      'before-context': 'B',
      'context': 'C',
      'max-count': 'm',
      'max-depth': 'd',
      'maxdepth': 'd',
      'hidden': '.',
      'no-ignore': 'no-ignore',
      'files': 'files',
      'color': 'color',
      'colour': 'color',
      'no-heading': 'no-heading',
      'heading': 'heading',
      'threads': 'j',
      'sort': 'sort',
      'sort-files': 'sort-files',
      'text': 'a',
      'multiline': 'U',
      'no-messages': 'no-messages',
      'replace': 'r',
      'encoding': 'E',
    },
    longValued: {'e', 'g', 't', 'T', 'A', 'B', 'C', 'm', 'd', 'j', 'sort', 'r', 'E', 'color'},
  );
  if (o.has('r')) throw const CommandError('--replace is not supported in the sandbox; use sed', 2);
  final s = _Search()
    ..rg = true
    ..recursive = true
    ..flavor = o.has('F') ? RegexFlavor.fixed : RegexFlavor.perl
    ..lineNumbers = !o.has('N')
    ..filesWithMatches = o.has('l')
    ..filesWithout = o.has('files-without-match')
    ..count = o.has('c')
    ..invert = o.has('v')
    ..word = o.has('w')
    ..line = o.has('x')
    ..onlyMatching = o.has('o')
    ..quiet = o.has('q')
    ..noMessages = o.has('no-messages')
    ..text = o.has('a')
    ..hidden = o.has('.') || o.count('u') >= 2
    ..noIgnore = o.has('no-ignore') || o.has('u');
  if (o.has('H')) s.withFilename = true;
  if (o.has('I')) s.withFilename = false;
  if (o.has('m')) s.maxCount = parseCount(o.value('m'), 'max count');
  if (o.has('d')) s.maxDepth = parseCount(o.value('d'), 'max depth');
  final ctxN = o.has('C') ? parseCount(o.value('C'), 'context') : 0;
  s.contextGiven = o.has('A') || o.has('B') || o.has('C');
  s
    ..before = o.has('B') ? parseCount(o.value('B'), 'context') : ctxN
    ..after = o.has('A') ? parseCount(o.value('A'), 'context') : ctxN;
  for (final g in o.values('g')) {
    if (g.startsWith('!')) {
      s.negGlobs.add(g.substring(1));
    } else {
      s.globs.add(g);
    }
  }
  for (final t in o.values('t')) {
    final globs = _rgTypes[t];
    if (globs == null) throw CommandError('unrecognized file type: $t', 2);
    s.globs.addAll(globs);
  }
  for (final t in o.values('T')) {
    s.negGlobs.addAll(_rgTypes[t] ?? const []);
  }
  var operands = o.operands;
  if (o.has('files')) return _listFiles(ctx, s, operands);
  s.patterns.addAll(o.values('e'));
  if (!o.has('e')) {
    if (operands.isEmpty) {
      ctx.stderr.writeln('rg: no pattern given (usage: rg [OPTIONS] PATTERN [PATH ...])');
      return 2;
    }
    s.patterns.add(operands.first);
    operands = operands.sublist(1);
  }
  // Smart case unless told otherwise.
  if (o.has('i')) {
    s.ignoreCase = true;
  } else if (!o.has('s')) {
    final literal = s.patterns.join().replaceAll(RegExp(r'\\[a-zA-Z]'), '');
    s.ignoreCase = literal == literal.toLowerCase();
  }
  if (operands.length == 1 && s.withFilename == null) {
    final st = await ctx.fs.stat(ctx.resolve(operands.first));
    if (st != null && !st.isDir) s.withFilename = false;
  }
  return _run(ctx, s, operands, 'rg');
}

/// Filters that decide which directories and files a recursive walk visits.
class _Walker {
  _Walker(this.s, this.ignore);
  final _Search s;
  final GitIgnore? ignore;

  bool skipDir(String path, String root) {
    final name = VfsPath.basename(path);
    if (name == '.git') return true;
    if (s.excludeDir.any((p) => globMatch(p, name))) return true;
    if (s.maxDepth != null && relativeTo(root, path).split('/').length >= s.maxDepth!) return true;
    if (!s.rg) return false;
    if (_rgSkipDirs.contains(name)) return true;
    if (!s.hidden && name.startsWith('.')) return true;
    return !s.noIgnore && (ignore?.ignores(path, isDir: true) ?? false);
  }

  bool allowFile(String path, String rel) {
    final name = VfsPath.basename(path);
    if (s.include.isNotEmpty && !s.include.any((p) => globMatch(p, name))) return false;
    if (s.exclude.any((p) => globMatch(p, name))) return false;
    if (!s.rg) return true;
    if (!s.hidden && name.startsWith('.')) return false;
    bool matches(String g) => g.contains('/') ? globMatch(g, rel, pathMode: true) : globMatch(g, name);
    if (s.globs.isNotEmpty && !s.globs.any(matches)) return false;
    if (s.negGlobs.any(matches)) return false;
    return s.noIgnore || !(ignore?.ignores(path, isDir: false) ?? false);
  }
}

Future<GitIgnore?> _loadIgnore(ShellContext ctx, _Search s) async {
  if (!s.rg || s.noIgnore) return null;
  try {
    final text = await ctx.fs.readText('.gitignore');
    return text == null ? null : GitIgnore(text);
  } on VfsException {
    return null;
  }
}

Future<int> _listFiles(ShellContext ctx, _Search s, List<String> operands) async {
  final walker = _Walker(s, await _loadIgnore(ctx, s));
  final roots = operands.isEmpty ? ['.'] : operands;
  for (final root in roots) {
    final path = ctx.resolve(root);
    final st = await ctx.fs.stat(path);
    if (st == null) {
      ctx.stderr.writeln('rg: $root: No such file or directory (os error 2)');
      continue;
    }
    if (!st.isDir) {
      ctx.stdout.writeln(root);
      continue;
    }
    await for (final e in ctx.fs.walk(path, skip: (d) => walker.skipDir(d, path))) {
      if (e.isDir) continue;
      final rel = relativeTo(path, e.path);
      if (!walker.allowFile(e.path, rel)) continue;
      ctx.stdout.writeln(operands.isEmpty ? rel : joinDisplay(root, rel));
    }
  }
  return 0;
}

Future<int> _run(ShellContext ctx, _Search s, List<String> operands, String name) async {
  final patterns = s.patterns.expand((p) => p.split('\n')).toList();
  final re = compilePatterns(patterns, flavor: s.flavor, ignoreCase: s.ignoreCase, word: s.word, line: s.line);
  final implicit = operands.isEmpty && s.recursive;
  final targets = operands.isEmpty ? [s.recursive ? '.' : '-'] : operands;
  final multi = s.withFilename ?? (s.recursive || targets.length > 1);
  final walker = _Walker(s, await _loadIgnore(ctx, s));
  var matched = false;
  var error = false;

  for (final target in targets) {
    if (ctx.cancelled) break;
    if (target == '-') {
      if (_searchText(ctx, s, re, multi ? '(standard input)' : null, ctx.stdin)) matched = true;
      if (matched && s.quiet) return 0;
      continue;
    }
    final path = ctx.resolve(target);
    final st = await ctx.fs.stat(path);
    if (st == null) {
      if (!s.noMessages) ctx.stderr.writeln('$name: $target: No such file or directory');
      error = true;
      continue;
    }
    if (st.isDir) {
      if (!s.recursive) {
        if (!s.noMessages) ctx.stderr.writeln('$name: $target: Is a directory');
        error = true;
        continue;
      }
      final display = target.replaceFirst(RegExp(r'(?<=.)/+$'), '');
      await for (final e in ctx.fs.walk(path, skip: (d) => walker.skipDir(d, path))) {
        if (ctx.cancelled) break;
        if (e.isDir) continue;
        final rel = relativeTo(path, e.path);
        if (!walker.allowFile(e.path, rel)) continue;
        final bytes = await ctx.fs.readBytes(e.path);
        if (bytes == null || (!s.text && looksBinary(bytes))) continue;
        final shown = implicit ? rel : joinDisplay(display, rel);
        if (_searchText(ctx, s, re, multi ? shown : null, utf8.decode(bytes, allowMalformed: true), name: shown)) {
          matched = true;
          if (s.quiet) return 0;
        }
      }
      continue;
    }
    final bytes = await ctx.fs.readBytes(path) ?? const <int>[];
    final text = utf8.decode(bytes, allowMalformed: true);
    if (!s.text && looksBinary(bytes)) {
      final hit = splitLines(text).any((l) => re.hasMatch(l) != s.invert);
      if (hit) {
        matched = true;
        if (s.quiet) return 0;
        if (s.filesWithMatches) {
          ctx.stdout.writeln(target);
        } else if (s.count) {
          ctx.stdout.writeln(multi ? '$target:1' : '1');
        } else if (!s.filesWithout) {
          ctx.stdout.writeln('Binary file $target matches');
        }
      } else if (s.filesWithout) {
        ctx.stdout.writeln(target);
      }
      continue;
    }
    if (_searchText(ctx, s, re, multi ? target : null, text, name: target)) {
      matched = true;
      if (s.quiet) return 0;
    }
  }
  if (error && !(s.quiet && matched)) return 2;
  return matched ? 0 : 1;
}

/// Searches one text; [prefix] is the file name shown before each line.
bool _searchText(ShellContext ctx, _Search s, RegExp re, String? prefix, String text, {String? name}) {
  final lines = splitLines(text);
  bool isMatch(String l) => re.hasMatch(l) != s.invert;
  final label = name ?? prefix ?? '(standard input)';
  final out = ctx.stdout;

  if (s.filesWithMatches || s.filesWithout || s.quiet || s.count) {
    var n = 0;
    for (final l in lines) {
      if (!isMatch(l)) continue;
      n++;
      if (s.filesWithMatches || s.filesWithout || s.quiet) break;
      if (s.maxCount != null && n >= s.maxCount!) break;
    }
    if (s.count && !s.filesWithMatches && !s.filesWithout && !s.quiet) {
      if (!(s.rg && n == 0)) out.writeln(prefix != null ? '$prefix:$n' : '$n');
    } else if (s.filesWithMatches && n > 0) {
      out.writeln(label);
    } else if (s.filesWithout && n == 0) {
      out.writeln(label);
    }
    return n > 0;
  }

  final hasContext = s.contextGiven;
  var n = 0;
  var lastPrinted = -1;
  var pendingAfter = 0;
  void emit(int i, String sep, String text) {
    final b = StringBuffer();
    if (prefix != null) b.write('$prefix$sep');
    if (s.lineNumbers) b.write('${i + 1}$sep');
    b.write(text);
    out.writeln(b);
  }

  for (var i = 0; i < lines.length; i++) {
    final done = s.maxCount != null && n >= s.maxCount!;
    if (!done && isMatch(lines[i])) {
      n++;
      final from = math.max(lastPrinted + 1, i - s.before);
      if (hasContext && lastPrinted >= 0 && from > lastPrinted + 1) out.writeln('--');
      for (var j = from; j < i; j++) {
        emit(j, '-', lines[j]);
      }
      if (s.onlyMatching) {
        if (!s.invert) {
          for (final m in re.allMatches(lines[i])) {
            if (m[0]!.isNotEmpty) emit(i, ':', m[0]!);
          }
        }
      } else {
        emit(i, ':', lines[i]);
      }
      lastPrinted = i;
      pendingAfter = s.after;
    } else if (pendingAfter > 0) {
      emit(i, '-', lines[i]);
      lastPrinted = i;
      pendingAfter--;
    } else if (done) {
      break;
    }
  }
  return n > 0;
}
