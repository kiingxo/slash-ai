import 'dart:convert';
import 'dart:typed_data';

import '../core/util/line_diff.dart';
import '../env/command_policy.dart';
import '../env/environment.dart';
import '../github/models.dart';
import '../ops/models.dart';
import '../ops/ops_state.dart';
import '../ops/parsers.dart' show shellQuote;
import 'checkout.dart';
import 'gitignore.dart';
import 'native_exec_stub.dart' if (dart.library.io) 'native_exec_io.dart' as native;
import 'shell/shell.dart';
import 'vfs.dart';

enum FileState { added, modified, deleted }

class FileStatus {
  const FileStatus(this.path, this.state, {this.before, this.after, this.binary = false});

  final String path;
  final FileState state;
  final String? before;
  final String? after;
  final bool binary;

  String get code => switch (state) {
    FileState.added => 'A',
    FileState.modified => 'M',
    FileState.deleted => 'D',
  };
}

/// A repository checked out on this device.
///
/// [work] is the tree the agent edits; [base] is the pristine checkout used
/// for status and diffs, like git's index. Commands run in a jailed
/// [SandboxShell] that works on every platform; unknown programs fall back
/// to the device's native shell where the OS allows it, and the `remote`
/// command syncs the tree to one of the user's servers and runs it there.
class WorkspaceEnvironment extends AgentEnvironment {
  WorkspaceEnvironment({
    required this.repo,
    required this.branch,
    required this.baseSha,
    required this.work,
    required this.base,
    required this.policy,
    required this.journal,
    this.pool,
    this.servers = const [],
  }) {
    shell = SandboxShell(work, env: {
      'HOME': '/',
      'USER': 'slash',
      'REPO': repo.fullName,
      'BRANCH': branch,
    })
      ..register('git', _git)
      ..register('remote', _remote);
    if (native.nativeExecSupported && work.hostRoot != null) shell.fallback = _native;
  }

  final RepoRef repo;
  final String branch;
  final String baseSha;
  final Vfs work;
  final Vfs base;
  final SshPool? pool;
  final List<ServerProfile> servers;
  late final SandboxShell shell;

  @override
  final ExecPolicy policy;
  @override
  final ChangeJournal journal;

  @override
  String get id => 'workspace:${repo.fullName}@$branch';
  @override
  String get name => '${repo.name}@$branch';
  @override
  EnvKind get kind => EnvKind.workspace;
  @override
  String get cwd => VfsPath.display(shell.cwd);

  static bool get canRunNative => native.nativeExecSupported;

  @override
  String get describe => [
    'a checkout of ${repo.fullName} at `$branch` (${baseSha.substring(0, baseSha.length.clamp(0, 7))}) on the user\'s phone.',
    'Commands run in a sandboxed POSIX shell (coreutils, grep/rg, find, sed, diff, git status/diff).',
    if (canRunNative) 'Programs the sandbox lacks run natively through ${native.nativeShellName}.',
    if (servers.isNotEmpty)
      'To build or run tests with real toolchains, use `remote <server> <command>`; it syncs the tree to '
          '~/.slash/ws/${repo.name} on that server first and pulls changed files back. Servers: ${servers.map((s) => s.name).join(', ')}.',
  ].join(' ');

  @override
  String resolve(String path) => VfsPath.display(VfsPath.resolve(shell.cwd, path));

  String _rel(String path) => VfsPath.resolve(shell.cwd, path);

  @override
  Future<String?> read(String path) async {
    final rel = _rel(path);
    final s = await work.stat(rel);
    if (s == null) return null;
    if (s.isDir) throw EnvException('${VfsPath.display(rel)} is a directory.');
    final bytes = (await work.readBytes(rel))!;
    if (looksBinary(bytes)) throw EnvException('${VfsPath.display(rel)} is a binary file (${bytes.length} bytes).');
    return utf8.decode(bytes, allowMalformed: true);
  }

  @override
  Future<void> write(String path, String content) async {
    final rel = _rel(path);
    final before = await work.exists(rel) ? await work.readText(rel) : null;
    await work.writeText(rel, content);
    journal.record(JournalEntry(path: rel, before: before, after: content, at: DateTime.now(), sessionId: activeSession));
  }

  @override
  Future<bool> delete(String path) async {
    final rel = _rel(path);
    final before = await work.readText(rel);
    if (before == null) return false;
    await work.delete(rel);
    journal.record(JournalEntry(path: rel, before: before, after: null, at: DateTime.now(), sessionId: activeSession));
    return true;
  }

  @override
  Future<void> rawWrite(String path, String content) => work.writeText(VfsPath.normalize(path), content);

  @override
  Future<void> rawDelete(String path) async => work.delete(VfsPath.normalize(path));

  @override
  bool needsApproval(String command) {
    final usesRemote = RegExp(r'(^|[;&|(]\s*)remote\s').hasMatch(command.trim());
    return usesRemote && policy.needsApproval(CommandClass.mutating);
  }

  @override
  Future<ExecResult> exec(String command, {Duration timeout = const Duration(minutes: 2)}) async {
    final watch = Stopwatch()..start();
    final r = await shell.run(command, timeout: timeout, maxOutput: 60000);
    return ExecResult(
      exitCode: r.exitCode,
      stdout: r.stdout,
      stderr: r.stderr,
      elapsed: watch.elapsed,
      truncated: r.truncated,
      where: 'sandbox',
    );
  }

  // ---------------------------------------------------------------- status

  Future<GitIgnore> _ignore() async {
    final ig = GitIgnore();
    final root = await work.readText('.gitignore');
    if (root != null) ig.addFile('', root);
    return ig;
  }

  /// Files that differ from the checkout, like `git status`.
  Future<List<FileStatus>> status() async {
    final ig = await _ignore();
    bool skip(String p) => ig.ignores(p, isDir: true);
    final workFiles = <String, VfsStat>{
      await for (final e in work.walk('', skip: skip))
        if (!e.isDir && !ig.ignores(e.path)) e.path: e,
    };
    final baseFiles = <String, VfsStat>{
      await for (final e in base.walk('', skip: (p) => p == '.git'))
        if (!e.isDir) e.path: e,
    };
    final out = <FileStatus>[];
    for (final path in ({...workFiles.keys, ...baseFiles.keys}.toList()..sort())) {
      final w = workFiles[path];
      final b = baseFiles[path];
      if (w != null && b == null) {
        final bytes = (await work.readBytes(path))!;
        final bin = looksBinary(bytes);
        out.add(FileStatus(path, FileState.added, after: bin ? null : utf8.decode(bytes, allowMalformed: true), binary: bin));
      } else if (w == null && b != null) {
        if (ig.ignores(path)) continue;
        final bytes = (await base.readBytes(path))!;
        final bin = looksBinary(bytes);
        out.add(FileStatus(path, FileState.deleted, before: bin ? null : utf8.decode(bytes, allowMalformed: true), binary: bin));
      } else if (w != null && b != null) {
        if (w.size == b.size && w.size > 512 * 1024) continue;
        final wb = (await work.readBytes(path))!;
        final bb = (await base.readBytes(path))!;
        if (_same(wb, bb)) continue;
        final bin = looksBinary(wb) || looksBinary(bb);
        out.add(FileStatus(
          path,
          FileState.modified,
          before: bin ? null : utf8.decode(bb, allowMalformed: true),
          after: bin ? null : utf8.decode(wb, allowMalformed: true),
          binary: bin,
        ));
      }
    }
    return out;
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Puts [path] back to its checked-out content (or removes it if new).
  Future<void> restore(String path) async {
    final rel = VfsPath.normalize(path);
    final orig = await base.readBytes(rel);
    if (orig == null) {
      await work.delete(rel, recursive: true);
    } else {
      await work.writeBytes(rel, orig);
    }
  }

  /// Makes the working tree match [files] for the given paths (used when the
  /// editor or the Ship screen changes the staged set).
  Future<void> apply(Map<String, String?> files) async {
    for (final MapEntry(key: path, value: content) in files.entries) {
      if (content == null) {
        await work.delete(path);
      } else {
        await work.writeText(path, content);
      }
    }
  }

  // ------------------------------------------------------------ git builtin

  Future<int> _git(ShellContext ctx, List<String> args) async {
    final sub = args.isEmpty ? 'status' : args.first;
    final rest = args.skip(1).where((a) => a != '--').toList();
    switch (sub) {
      case 'status':
        final st = await status();
        final short = rest.contains('-s') || rest.contains('--short') || rest.contains('--porcelain');
        if (!short) ctx.stdout.writeln('On branch $branch (base ${baseSha.substring(0, baseSha.length.clamp(0, 7))})');
        if (st.isEmpty) {
          if (!short) ctx.stdout.writeln('nothing to commit, working tree clean');
          return 0;
        }
        if (!short) ctx.stdout.writeln('Changes (shipped from the Ship screen as one commit):');
        for (final f in st) {
          ctx.stdout.writeln(short ? ' ${f.code} ${f.path}' : '  ${f.state.name.padRight(9)} ${f.path}');
        }
        return 0;
      case 'diff':
        final stat = rest.remove('--stat');
        final nameOnly = rest.remove('--name-only');
        final filter = rest.where((a) => !a.startsWith('-')).map((p) => VfsPath.resolve(ctx.cwd, p)).toList();
        var total = (0, 0);
        for (final f in await status()) {
          if (filter.isNotEmpty && !filter.any((p) => VfsPath.isWithin(p, f.path))) continue;
          if (nameOnly) {
            ctx.stdout.writeln(f.path);
            continue;
          }
          if (f.binary) {
            ctx.stdout.writeln('Binary file ${f.path} ${f.state.name}');
            continue;
          }
          final d = LineDiff.compute(f.before ?? '', f.after ?? '');
          if (stat) {
            ctx.stdout.writeln(' ${f.path} | +${d.additions} -${d.deletions}');
            total = (total.$1 + d.additions, total.$2 + d.deletions);
          } else {
            ctx.stdout.writeln('diff --git a/${f.path} b/${f.path}');
            if (f.state == FileState.added) ctx.stdout.writeln('new file');
            if (f.state == FileState.deleted) ctx.stdout.writeln('deleted file');
            ctx.stdout.write(d.unified(path: f.path));
          }
        }
        if (stat) ctx.stdout.writeln(' total +${total.$1} -${total.$2}');
        return 0;
      case 'restore' || 'checkout':
        final paths = rest.where((a) => !a.startsWith('-')).toList();
        if (paths.isEmpty) {
          ctx.stderr.writeln('git $sub: give the paths to restore');
          return 1;
        }
        final st = await status();
        for (final p in paths) {
          final rel = VfsPath.resolve(ctx.cwd, p);
          for (final f in st.where((f) => VfsPath.isWithin(rel, f.path))) {
            await restore(f.path);
          }
        }
        return 0;
      case 'log':
        ctx.stdout.writeln('commit $baseSha ($branch)\n\nCheckout of ${repo.fullName}. History lives on GitHub; use the git tools of the agent for commits.');
        return 0;
      case 'branch' || 'rev-parse':
        ctx.stdout.writeln(sub == 'branch' ? '* $branch' : baseSha);
        return 0;
      case 'add' || 'commit' || 'push' || 'stash':
        ctx.stdout.writeln('Changes are tracked automatically. The user reviews and ships them from the Ship screen.');
        return 0;
      default:
        ctx.stderr.writeln('git $sub is not available in the sandbox. Supported: status, diff, restore, log, branch.');
        return 1;
    }
  }

  // --------------------------------------------------------- native and SSH

  Future<int> _native(ShellContext ctx, List<String> argv) async {
    final root = work.hostRoot!;
    final cmd = argv.map((a) => RegExp(r'^[\w@%+=:,./-]+$').hasMatch(a) ? a : shellQuote(a)).join(' ');
    final input = ctx.stdin.isEmpty ? '' : ' <<\'__SLASH_EOF__\'\n${ctx.stdin}\n__SLASH_EOF__';
    final r = await native.nativeExec('$cmd$input', workingDirectory: ctx.cwd.isEmpty ? root : '$root/${ctx.cwd}', timeout: const Duration(minutes: 5));
    ctx.stdout.write(r.stdout);
    ctx.stderr.write(r.stderr);
    if (r.exitCode == 127) ctx.stderr.writeln('(not in the sandbox or on this device; try `remote <server> ${argv.first} …`)');
    return r.exitCode;
  }

  Future<int> _remote(ShellContext ctx, List<String> args) async {
    if (args.length < 2) {
      ctx.stderr.writeln('usage: remote <server> <command…>');
      return 2;
    }
    final p = pool;
    final key = args.first.toLowerCase();
    final server = servers.where((s) => s.name.toLowerCase() == key || s.host.toLowerCase() == key || s.id == args.first).firstOrNull;
    if (p == null || server == null) {
      ctx.stderr.writeln('remote: unknown server "${args.first}". Known: ${servers.map((s) => s.name).join(', ')}');
      return 2;
    }
    final r = await runOnServer(p, server, args.skip(1).join(' '), subdir: ctx.cwd);
    ctx.stdout.write(r.stdout);
    ctx.stderr.write(r.stderr);
    return r.exitCode;
  }

  /// Syncs the working tree to [server], runs [command] there, and copies
  /// files the command created or changed back into the workspace.
  Future<ExecResult> runOnServer(SshPool p, ServerProfile server, String command, {String subdir = ''}) async {
    final conn = await p.connect(server.id);
    final dir = '.slash/ws/${repo.owner}-${repo.name}';
    final ig = await _ignore();
    final files = <String, List<int>>{
      await for (final e in work.walk('', skip: (x) => ig.ignores(x, isDir: true)))
        if (!e.isDir && !ig.ignores(e.path)) e.path: (await work.readBytes(e.path))!,
    };
    final deleted = (await status()).where((f) => f.state == FileState.deleted).map((f) => f.path).toList();
    final upload = await conn.runRaw(
      'mkdir -p ~/$dir && cd ~/$dir && tar xzf - && touch .slash-stamp'
      '${deleted.isEmpty ? '' : ' && rm -f -- ${deleted.map(shellQuote).join(' ')}'}',
      stdin: packTarGz(files),
      timeout: const Duration(minutes: 3),
    );
    if (upload.exitCode != 0) {
      return ExecResult(exitCode: upload.exitCode ?? 1, stdout: '', stderr: 'Sync to ${server.name} failed: ${upload.stderrText}', where: server.name);
    }
    final cd = subdir.isEmpty ? '~/$dir' : '~/$dir/${shellQuote(subdir)}';
    final run = await conn.runRaw('cd $cd && { $command; }', timeout: const Duration(minutes: 15));
    // Pull back files the command touched (formatters, codegen, lockfiles).
    final back = await conn.runRaw(
      "cd ~/$dir && find . -type f -newer .slash-stamp -size -1024k -not -path './.git/*' -not -name .slash-stamp | head -300 | tar czf - -T - 2>/dev/null",
      timeout: const Duration(minutes: 2),
    );
    var pulled = 0;
    if (back.exitCode == 0 && back.stdout.isNotEmpty) {
      try {
        for (final MapEntry(key: path, value: bytes) in extractTarGzFlat(back.stdout).entries) {
          if (ig.ignores(path) || looksBinary(bytes)) continue;
          final before = await work.readText(path);
          final after = utf8.decode(bytes, allowMalformed: true);
          if (before == after) continue;
          await work.writeBytes(path, bytes);
          journal.record(JournalEntry(path: path, before: before, after: after, at: DateTime.now(), sessionId: activeSession));
          pulled++;
        }
      } on Object {
        // Nothing usable to pull back.
      }
    }
    return ExecResult(
      exitCode: run.exitCode ?? -1,
      stdout: run.stdoutText + (pulled > 0 ? '\n[slash] pulled $pulled changed file${pulled == 1 ? '' : 's'} back from ${server.name}\n' : ''),
      stderr: run.stderrText,
      elapsed: run.elapsed,
      where: server.name,
    );
  }
}
