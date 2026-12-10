/// File and directory commands: cd, pwd, ls, tree, mkdir, rm, cp, mv, ...
library;

import 'dart:convert';

import '../../vfs.dart';
import '../context.dart';
import '../glob.dart';
import 'common.dart';

/// The filesystem builtins by name.
Map<String, ShellCommand> fsCommands() => {
  'cd': _cd,
  'pwd': _pwd,
  'ls': _ls,
  'tree': _tree,
  'mkdir': _mkdir,
  'rmdir': _rmdir,
  'rm': _rm,
  'cp': _cp,
  'mv': _mv,
  'touch': _touch,
  'ln': _ln,
  'stat': _stat,
  'du': _du,
  'file': _file,
  'realpath': _realpath,
  'readlink': _realpath,
  'basename': _basename,
  'dirname': _dirname,
};

Future<int> _cd(ShellContext ctx, List<String> args) async {
  final operands = args.where((a) => a != '-L' && a != '-P' && a != '--').toList();
  if (operands.length > 1) throw const CommandError('too many arguments');
  var target = operands.isEmpty ? (ctx.env['HOME'] ?? '/') : operands.first;
  var announce = false;
  if (target == '-') {
    target = ctx.env['OLDPWD'] ?? '/';
    announce = true;
  }
  final path = ctx.resolve(target);
  final st = await ctx.fs.stat(path);
  if (st == null) throw CommandError('$target: No such file or directory');
  if (!st.isDir) throw CommandError('$target: Not a directory');
  ctx.env['OLDPWD'] = VfsPath.display(ctx.cwd);
  ctx.cwd = path;
  ctx.env['PWD'] = VfsPath.display(path);
  if (announce) ctx.stdout.writeln(VfsPath.display(path));
  return 0;
}

Future<int> _pwd(ShellContext ctx, List<String> args) async {
  ctx.stdout.writeln(VfsPath.display(ctx.cwd));
  return 0;
}

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _lsDate(DateTime t) {
  final now = DateTime.now();
  final day = t.day.toString().padLeft(2);
  final recent = now.difference(t).inDays.abs() < 180;
  final tail = recent ? '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}' : ' ${t.year}';
  return '${_months[t.month - 1]} $day $tail';
}

Future<int> _ls(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'laA1RhtrSdFpGU',
    long: {
      'all': 'a',
      'almost-all': 'A',
      'recursive': 'R',
      'human-readable': 'h',
      'reverse': 'r',
      'directory': 'd',
      'classify': 'F',
      'color': 'G',
      'group-directories-first': 'G',
    },
  );
  final long = o.has('l');
  final all = o.has('a');
  final almost = all || o.has('A');
  final recursive = o.has('R');
  final human = o.has('h');
  final operands = o.operands.isEmpty ? ['.'] : o.operands;
  var status = 0;

  int compare(VfsStat a, VfsStat b) {
    var c = 0;
    if (o.has('t')) c = b.modified.compareTo(a.modified);
    if (c == 0 && o.has('S')) c = b.size.compareTo(a.size);
    if (c == 0) c = a.name.compareTo(b.name);
    return o.has('r') ? -c : c;
  }

  String render(String name, VfsStat st, List<VfsStat> peers) {
    final suffix = st.isDir ? '/' : '';
    if (!long) return '$name$suffix';
    final sizes = peers.map((p) => human ? humanSize(p.isDir ? 4096 : p.size) : '${p.isDir ? 4096 : p.size}');
    final width = sizes.fold<int>(1, (w, s) => s.length > w ? s.length : w);
    final size = human ? humanSize(st.isDir ? 4096 : st.size) : '${st.isDir ? 4096 : st.size}';
    final mode = st.isDir ? 'drwxr-xr-x' : '-rw-r--r--';
    return '$mode 1 user user ${size.padLeft(width)} ${_lsDate(st.modified)} $name$suffix';
  }

  final files = <(String, VfsStat)>[];
  final dirs = <(String, VfsStat)>[];
  for (final op in operands) {
    final st = await ctx.fs.stat(ctx.resolve(op));
    if (st == null) {
      ctx.stderr.writeln("ls: cannot access '$op': No such file or directory");
      status = 2;
    } else if (st.isDir && !o.has('d')) {
      dirs.add((op, st));
    } else {
      files.add((op, st));
    }
  }
  files.sort((a, b) => compare(a.$2, b.$2));
  final fileStats = files.map((e) => e.$2).toList();
  for (final (name, st) in files) {
    ctx.stdout.writeln(render(name, st, fileStats));
  }
  var first = files.isEmpty;

  Future<void> listDir(String display, String path) async {
    if (ctx.cancelled) return;
    final entries = (await ctx.fs.list(path)).where((e) => almost || !e.name.startsWith('.')).toList()..sort(compare);
    if (!first) ctx.stdout.writeln();
    first = false;
    if (operands.length > 1 || recursive) ctx.stdout.writeln('$display:');
    final self = await ctx.fs.stat(path);
    final rows = <(String, VfsStat)>[
      if (all && self != null) ('.', self),
      if (all && self != null) ('..', self),
      for (final e in entries) (e.name, e),
    ];
    final peers = rows.map((r) => r.$2).toList();
    for (final (name, st) in rows) {
      ctx.stdout.writeln(render(name, st, peers));
    }
    if (recursive) {
      for (final e in entries.where((e) => e.isDir)) {
        await listDir(joinDisplay(display, e.name), e.path);
      }
    }
  }

  dirs.sort((a, b) => a.$1.compareTo(b.$1));
  for (final (op, _) in dirs) {
    await listDir(op, ctx.resolve(op));
  }
  return status;
}

Future<int> _tree(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'adfi', valued: 'LI', long: {'dirsfirst': 'D'});
  final maxDepth = o.has('L') ? parseCount(o.value('L'), 'level') : null;
  final ignore = o.values('I').expand((p) => p.split('|')).toList();
  final roots = o.operands.isEmpty ? ['.'] : o.operands;
  var dirs = 0;
  var files = 0;
  var status = 0;

  Future<void> walk(String path, String prefix, int depth) async {
    if (maxDepth != null && depth > maxDepth) return;
    if (ctx.cancelled) return;
    final entries = (await ctx.fs.list(path))
        .where((e) => e.name != '.git')
        .where((e) => o.has('a') || !e.name.startsWith('.'))
        .where((e) => !o.has('d') || e.isDir)
        .where((e) => !ignore.any((p) => globMatch(p, e.name)))
        .toList();
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      final last = i == entries.length - 1;
      ctx.stdout.writeln('$prefix${last ? '└── ' : '├── '}${e.name}');
      if (e.isDir) {
        dirs++;
        await walk(e.path, '$prefix${last ? '    ' : '│   '}', depth + 1);
      } else {
        files++;
      }
    }
  }

  for (final root in roots) {
    final path = ctx.resolve(root);
    final st = await ctx.fs.stat(path);
    if (st == null || !st.isDir) {
      ctx.stdout.writeln('$root  [error opening dir]');
      status = 2;
      continue;
    }
    ctx.stdout.writeln(root);
    await walk(path, '', 1);
  }
  ctx.stdout.writeln();
  final d = '$dirs director${dirs == 1 ? 'y' : 'ies'}';
  ctx.stdout.writeln(o.has('d') ? d : '$d, $files file${files == 1 ? '' : 's'}');
  return status;
}

Future<int> _mkdir(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'pv',
    valued: 'm',
    long: {'parents': 'p', 'verbose': 'v', 'mode': 'm'},
    longValued: {'m'},
  );
  if (o.operands.isEmpty) throw const CommandError('missing operand', 1);
  var status = 0;
  for (final op in o.operands) {
    final path = ctx.resolve(op);
    final st = await ctx.fs.stat(path);
    if (st != null) {
      if (!o.has('p') || !st.isDir) {
        ctx.stderr.writeln("mkdir: cannot create directory '$op': File exists");
        status = 1;
      }
      continue;
    }
    if (!o.has('p') && !await parentExists(ctx.fs, path)) {
      ctx.stderr.writeln("mkdir: cannot create directory '$op': No such file or directory");
      status = 1;
      continue;
    }
    try {
      await ctx.fs.mkdir(path);
      if (o.has('v')) ctx.stdout.writeln("mkdir: created directory '$op'");
    } on VfsException {
      ctx.stderr.writeln("mkdir: cannot create directory '$op': Not a directory");
      status = 1;
    }
  }
  return status;
}

Future<int> _rmdir(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'pv', long: {'parents': 'p', 'verbose': 'v', 'ignore-fail-on-non-empty': 'i'});
  if (o.operands.isEmpty) throw const CommandError('missing operand');
  var status = 0;
  for (final op in o.operands) {
    var path = ctx.resolve(op);
    while (true) {
      final st = await ctx.fs.stat(path);
      String? error;
      if (st == null) {
        error = 'No such file or directory';
      } else if (!st.isDir) {
        error = 'Not a directory';
      } else if (path.isEmpty || (await ctx.fs.list(path)).isNotEmpty) {
        error = path.isEmpty ? 'Device or resource busy' : 'Directory not empty';
      }
      if (error != null) {
        if (!(o.has('i') && error == 'Directory not empty')) {
          ctx.stderr.writeln("rmdir: failed to remove '$op': $error");
          status = 1;
        }
        break;
      }
      await ctx.fs.delete(path);
      if (!o.has('p')) break;
      path = VfsPath.dirname(path);
      if (path.isEmpty) break;
    }
  }
  return status;
}

Future<int> _rm(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'rRfivdI',
    long: {
      'recursive': 'r',
      'force': 'f',
      'verbose': 'v',
      'dir': 'd',
      'interactive': 'i',
      'no-preserve-root': 'N',
      'preserve-root': 'P',
    },
  );
  final recursive = o.has('r') || o.has('R');
  final force = o.has('f');
  if (o.operands.isEmpty) {
    if (force) return 0;
    throw const CommandError('missing operand');
  }
  var status = 0;
  for (final op in o.operands) {
    final base = VfsPath.basename(op.replaceFirst(RegExp(r'/+$'), ''));
    if (base == '.' || base == '..') {
      ctx.stderr.writeln("rm: refusing to remove '.' or '..' directory: skipping '$op'");
      status = 1;
      continue;
    }
    final path = ctx.resolve(op);
    if (path.isEmpty) {
      ctx.stderr.writeln(
        recursive ? "rm: it is dangerous to operate recursively on '/'" : "rm: cannot remove '$op': Is a directory",
      );
      status = 1;
      continue;
    }
    final st = await ctx.fs.stat(path);
    if (st == null) {
      if (!force) {
        ctx.stderr.writeln("rm: cannot remove '$op': No such file or directory");
        status = 1;
      }
      continue;
    }
    if (st.isDir && !recursive) {
      if (o.has('d') && (await ctx.fs.list(path)).isEmpty) {
        await ctx.fs.delete(path);
        continue;
      }
      ctx.stderr.writeln("rm: cannot remove '$op': Is a directory");
      status = 1;
      continue;
    }
    await ctx.fs.delete(path, recursive: recursive);
    if (o.has('v')) ctx.stdout.writeln("removed ${st.isDir ? 'directory ' : ''}'$op'");
  }
  return status;
}

Future<void> _copyTree(Vfs fs, String from, String to) async {
  await fs.mkdir(to);
  await for (final e in fs.walk(from)) {
    final target = VfsPath.join(to, relativeTo(from, e.path));
    if (e.isDir) {
      await fs.mkdir(target);
    } else {
      await fs.writeBytes(target, await fs.readBytes(e.path) ?? const []);
    }
  }
}

Future<int> _cp(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'rRafinvpuTLPd',
    valued: 't',
    long: {
      'recursive': 'r',
      'archive': 'a',
      'force': 'f',
      'no-clobber': 'n',
      'verbose': 'v',
      'preserve': 'p',
      'target-directory': 't',
      'no-target-directory': 'T',
      'update': 'u',
    },
    longValued: {'t'},
  );
  final recursive = o.has('r') || o.has('R') || o.has('a');
  final ops = [...o.operands];
  final targetDir = o.value('t');
  if (targetDir != null) ops.add(targetDir);
  if (ops.isEmpty) throw const CommandError('missing file operand');
  if (ops.length == 1) throw CommandError("missing destination file operand after '${ops.first}'");
  final dest = ops.removeLast();
  final destPath = ctx.resolve(dest);
  final destSt = await ctx.fs.stat(destPath);
  final intoDir = (destSt?.isDir ?? false) && !o.has('T');
  if (ops.length > 1 && !intoDir) throw CommandError("target '$dest' is not a directory");
  var status = 0;
  for (final src in ops) {
    final srcPath = ctx.resolve(src);
    final st = await ctx.fs.stat(srcPath);
    if (st == null) {
      ctx.stderr.writeln("cp: cannot stat '$src': No such file or directory");
      status = 1;
      continue;
    }
    final contentsOnly = st.isDir && (src == '.' || src.endsWith('/.'));
    final target = intoDir && !contentsOnly ? VfsPath.join(destPath, VfsPath.basename(srcPath)) : destPath;
    if (st.isDir) {
      if (!recursive) {
        ctx.stderr.writeln("cp: -r not specified; omitting directory '$src'");
        status = 1;
        continue;
      }
      if (VfsPath.isWithin(srcPath, target)) {
        ctx.stderr.writeln("cp: cannot copy a directory, '$src', into itself, '$dest'");
        status = 1;
        continue;
      }
      final tSt = await ctx.fs.stat(target);
      if (tSt != null && !tSt.isDir) {
        ctx.stderr.writeln("cp: cannot overwrite non-directory '$dest' with directory '$src'");
        status = 1;
        continue;
      }
      if (!await parentExists(ctx.fs, target)) {
        ctx.stderr.writeln("cp: cannot create directory '$dest': No such file or directory");
        status = 1;
        continue;
      }
      await _copyTree(ctx.fs, srcPath, target);
    } else {
      if (target == srcPath) {
        ctx.stderr.writeln("cp: '$src' and '$dest' are the same file");
        status = 1;
        continue;
      }
      if (o.has('n') && await ctx.fs.exists(target)) continue;
      if (!await parentExists(ctx.fs, target)) {
        ctx.stderr.writeln("cp: cannot create regular file '$dest': No such file or directory");
        status = 1;
        continue;
      }
      await ctx.fs.writeBytes(target, await ctx.fs.readBytes(srcPath) ?? const []);
    }
    if (o.has('v')) ctx.stdout.writeln("'$src' -> '${intoDir ? joinDisplay(dest, VfsPath.basename(srcPath)) : dest}'");
  }
  return status;
}

Future<int> _mv(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'finvTu',
    valued: 't',
    long: {
      'force': 'f',
      'no-clobber': 'n',
      'verbose': 'v',
      'interactive': 'i',
      'target-directory': 't',
      'no-target-directory': 'T',
      'update': 'u',
    },
    longValued: {'t'},
  );
  final ops = [...o.operands];
  final targetDir = o.value('t');
  if (targetDir != null) ops.add(targetDir);
  if (ops.isEmpty) throw const CommandError('missing file operand');
  if (ops.length == 1) throw CommandError("missing destination file operand after '${ops.first}'");
  final dest = ops.removeLast();
  final destPath = ctx.resolve(dest);
  final destSt = await ctx.fs.stat(destPath);
  final intoDir = (destSt?.isDir ?? false) && !o.has('T');
  if (ops.length > 1 && !intoDir) throw CommandError("target '$dest' is not a directory");
  var status = 0;
  for (final src in ops) {
    final srcPath = ctx.resolve(src);
    final st = await ctx.fs.stat(srcPath);
    if (st == null || srcPath.isEmpty) {
      ctx.stderr.writeln("mv: cannot stat '$src': No such file or directory");
      status = 1;
      continue;
    }
    final target = intoDir ? VfsPath.join(destPath, VfsPath.basename(srcPath)) : destPath;
    final shown = intoDir ? joinDisplay(dest, VfsPath.basename(srcPath)) : dest;
    if (target == srcPath) {
      ctx.stderr.writeln("mv: '$src' and '$shown' are the same file");
      status = 1;
      continue;
    }
    if (st.isDir && VfsPath.isWithin(srcPath, target)) {
      ctx.stderr.writeln("mv: cannot move '$src' to a subdirectory of itself, '$shown'");
      status = 1;
      continue;
    }
    final tSt = await ctx.fs.stat(target);
    if (tSt != null) {
      if (o.has('n')) continue;
      if (tSt.isDir && !st.isDir) {
        ctx.stderr.writeln("mv: cannot overwrite directory '$shown' with non-directory");
        status = 1;
        continue;
      }
      if (!tSt.isDir && st.isDir) {
        ctx.stderr.writeln("mv: cannot overwrite non-directory '$shown' with directory '$src'");
        status = 1;
        continue;
      }
      if (tSt.isDir) {
        if ((await ctx.fs.list(target)).isNotEmpty) {
          ctx.stderr.writeln("mv: cannot move '$src' to '$shown': Directory not empty");
          status = 1;
          continue;
        }
        await ctx.fs.delete(target);
      }
    }
    if (!await parentExists(ctx.fs, target)) {
      ctx.stderr.writeln("mv: cannot move '$src' to '$shown': No such file or directory");
      status = 1;
      continue;
    }
    await ctx.fs.rename(srcPath, target);
    if (o.has('v')) ctx.stdout.writeln("renamed '$src' -> '$shown'");
  }
  return status;
}

Future<int> _touch(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'acmh',
    valued: 'drt',
    long: {'no-create': 'c', 'date': 'd', 'reference': 'r'},
    longValued: {'d', 'r'},
  );
  if (o.operands.isEmpty) throw const CommandError('missing file operand');
  var status = 0;
  for (final op in o.operands) {
    final path = ctx.resolve(op);
    final st = await ctx.fs.stat(path);
    if (st == null) {
      if (o.has('c')) continue;
      if (!await parentExists(ctx.fs, path)) {
        ctx.stderr.writeln("touch: cannot touch '$op': No such file or directory");
        status = 1;
        continue;
      }
      await ctx.fs.writeBytes(path, const []);
    } else if (!st.isDir) {
      await ctx.fs.writeBytes(path, await ctx.fs.readBytes(path) ?? const []);
    }
  }
  return status;
}

Future<int> _ln(ShellContext ctx, List<String> args) async =>
    throw const CommandError('links are not supported in the sandbox; copy the file with cp instead');

String _typeName(VfsStat st) => st.isDir ? 'directory' : (st.size == 0 ? 'regular empty file' : 'regular file');

String _isoTime(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

Future<int> _stat(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'Lt',
    valued: 'c',
    long: {'format': 'c', 'printf': 'P', 'dereference': 'L', 'terse': 't'},
    longValued: {'c', 'P'},
  );
  if (o.operands.isEmpty) throw const CommandError('missing operand');
  final format = o.value('c') ?? o.value('P');
  var status = 0;
  for (final op in o.operands) {
    final st = await ctx.fs.stat(ctx.resolve(op));
    if (st == null) {
      ctx.stderr.writeln("stat: cannot statx '$op': No such file or directory");
      status = 1;
      continue;
    }
    if (format != null) {
      final text = format.replaceAllMapped(RegExp(r'%(.)'), (m) {
        return switch (m[1]) {
          'n' => op,
          'N' => "'$op'",
          's' => '${st.size}',
          'F' => _typeName(st),
          'Y' => '${st.modified.millisecondsSinceEpoch ~/ 1000}',
          'y' => _isoTime(st.modified),
          'a' => st.isDir ? '755' : '644',
          'A' => st.isDir ? 'drwxr-xr-x' : '-rw-r--r--',
          'U' || 'G' => 'user',
          '%' => '%',
          _ => m[0]!,
        };
      });
      ctx.stdout.write(o.value('P') != null ? text : '$text\n');
      continue;
    }
    ctx.stdout
      ..writeln('  File: $op')
      ..writeln('  Size: ${st.size.toString().padRight(10)}\t${_typeName(st)}')
      ..writeln('Access: (${st.isDir ? '0755/drwxr-xr-x' : '0644/-rw-r--r--'})')
      ..writeln('Modify: ${_isoTime(st.modified)}');
  }
  return status;
}

Future<int> _du(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'shacbkmx',
    valued: 'd',
    long: {
      'summarize': 's',
      'human-readable': 'h',
      'all': 'a',
      'total': 'c',
      'bytes': 'b',
      'max-depth': 'd',
      'apparent-size': 'A',
    },
    longValued: {'d'},
  );
  final maxDepth = o.has('s') ? 0 : (o.has('d') ? parseCount(o.value('d'), 'maximum depth') : null);
  String fmt(int bytes) {
    if (o.has('h')) return humanSize(bytes);
    if (o.has('b')) return '$bytes';
    if (o.has('m')) return '${(bytes / (1024 * 1024)).ceil()}';
    return '${(bytes / 1024).ceil()}';
  }

  var total = 0;
  var status = 0;
  Future<int> measure(String path, String display, int depth) async {
    final st = await ctx.fs.stat(path);
    if (st == null) return 0;
    if (!st.isDir) {
      if (depth == 0 || (o.has('a') && (maxDepth == null || depth <= maxDepth))) {
        ctx.stdout.writeln('${fmt(st.size)}\t$display');
      }
      return st.size;
    }
    var sum = 0;
    for (final e in await ctx.fs.list(path)) {
      if (ctx.cancelled) break;
      sum += await measure(e.path, joinDisplay(display, e.name), depth + 1);
    }
    if (maxDepth == null || depth <= maxDepth) ctx.stdout.writeln('${fmt(sum)}\t$display');
    return sum;
  }

  for (final op in o.operands.isEmpty ? ['.'] : o.operands) {
    final path = ctx.resolve(op);
    if (await ctx.fs.stat(path) == null) {
      ctx.stderr.writeln("du: cannot access '$op': No such file or directory");
      status = 1;
      continue;
    }
    total += await measure(path, op, 0);
  }
  if (o.has('c')) ctx.stdout.writeln('${fmt(total)}\ttotal');
  return status;
}

Future<int> _file(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'bLiz', long: {'brief': 'b', 'mime': 'i'});
  if (o.operands.isEmpty) throw const CommandError('Usage: file [-b] FILE...');
  for (final op in o.operands) {
    final path = ctx.resolve(op);
    final st = await ctx.fs.stat(path);
    final String desc;
    if (st == null) {
      desc = "cannot open `$op' (No such file or directory)";
    } else if (st.isDir) {
      desc = 'directory';
    } else {
      final bytes = await ctx.fs.readBytes(path) ?? const <int>[];
      desc = _describe(bytes);
    }
    ctx.stdout.writeln(o.has('b') ? desc : '$op: $desc');
  }
  return 0;
}

String _describe(List<int> b) {
  bool starts(List<int> sig) =>
      b.length >= sig.length && List.generate(sig.length, (i) => b[i] == sig[i]).every((x) => x);
  if (b.isEmpty) return 'empty';
  if (starts([0x89, 0x50, 0x4e, 0x47])) return 'PNG image data';
  if (starts([0xff, 0xd8, 0xff])) return 'JPEG image data';
  if (starts([0x47, 0x49, 0x46, 0x38])) return 'GIF image data';
  if (starts([0x25, 0x50, 0x44, 0x46])) return 'PDF document';
  if (starts([0x50, 0x4b, 0x03, 0x04])) return 'Zip archive data';
  if (starts([0x1f, 0x8b])) return 'gzip compressed data';
  if (starts([0x7f, 0x45, 0x4c, 0x46])) return 'ELF executable';
  if (looksBinary(b)) return 'data';
  if (b.every((x) => x < 0x80)) {
    final text = ascii.decode(b, allowInvalid: true);
    if (text.startsWith('#!')) return 'script text executable, ASCII text';
    return 'ASCII text';
  }
  return 'Unicode text, UTF-8 text';
}

Future<int> _realpath(ShellContext ctx, List<String> args) async {
  final o = getopt(
    args,
    flags: 'emqsfnz',
    long: {'canonicalize-existing': 'e', 'canonicalize-missing': 'm', 'quiet': 'q'},
  );
  if (o.operands.isEmpty) throw const CommandError('missing operand');
  var status = 0;
  for (final op in o.operands) {
    final path = ctx.resolve(op);
    final st = await ctx.fs.stat(path);
    final ok = o.has('m') || (o.has('e') || o.has('f') ? st != null : await parentExists(ctx.fs, path) || st != null);
    if (!ok) {
      if (!o.has('q')) ctx.stderr.writeln('realpath: $op: No such file or directory');
      status = 1;
      continue;
    }
    ctx.stdout.writeln(VfsPath.display(path));
  }
  return status;
}

String _basenameOf(String name, [String suffix = '']) {
  var s = name.replaceFirst(RegExp(r'/+$'), '');
  if (s.isEmpty) return name.isEmpty ? '' : '/';
  s = VfsPath.basename(s);
  if (suffix.isNotEmpty && s != suffix && s.endsWith(suffix)) s = s.substring(0, s.length - suffix.length);
  return s;
}

Future<int> _basename(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'az', valued: 's', long: {'multiple': 'a', 'suffix': 's'}, longValued: {'s'});
  if (o.operands.isEmpty) throw const CommandError('missing operand');
  final suffix = o.value('s');
  if (o.has('a') || suffix != null) {
    for (final n in o.operands) {
      ctx.stdout.writeln(_basenameOf(n, suffix ?? ''));
    }
  } else {
    if (o.operands.length > 2) throw CommandError("extra operand '${o.operands[2]}'");
    ctx.stdout.writeln(_basenameOf(o.operands[0], o.operands.length > 1 ? o.operands[1] : ''));
  }
  return 0;
}

Future<int> _dirname(ShellContext ctx, List<String> args) async {
  final o = getopt(args, flags: 'z');
  if (o.operands.isEmpty) throw const CommandError('missing operand');
  for (final n in o.operands) {
    var s = n.replaceFirst(RegExp(r'/+$'), '');
    if (s.isEmpty) {
      ctx.stdout.writeln(n.isEmpty ? '.' : '/');
      continue;
    }
    final i = s.lastIndexOf('/');
    if (i < 0) {
      ctx.stdout.writeln('.');
      continue;
    }
    s = s.substring(0, i).replaceFirst(RegExp(r'/+$'), '');
    ctx.stdout.writeln(s.isEmpty ? '/' : s);
  }
  return 0;
}
