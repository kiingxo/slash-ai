/// Types shared by the sandbox shell and its commands.
library;

import '../vfs.dart';

/// A command implementation. Returns its exit status.
typedef ShellCommand = Future<int> Function(ShellContext ctx, List<String> args);

/// Runs a nested command on behalf of [parent] (used by `xargs`, `find -exec`
/// and `env`). Output defaults to the parent's streams.
typedef ShellRunner = Future<int> Function(
  ShellContext parent,
  List<String> argv, {
  String stdin,
  StringSink? stdout,
  StringSink? stderr,
  Map<String, String>? env,
});

/// The outcome of one [SandboxShell.run] call.
class ShellResult {
  ShellResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.truncated = false,
    this._combined,
  });

  final int exitCode;
  final String stdout;
  final String stderr;

  /// True when output went past the cap and was cut short.
  bool truncated;
  final String? _combined;

  /// Stdout and stderr interleaved in the order they were written.
  String get output {
    final c = _combined;
    if (c != null) return c;
    if (stderr.isEmpty) return stdout;
    if (stdout.isEmpty) return stderr;
    return stdout.endsWith('\n') ? '$stdout$stderr' : '$stdout\n$stderr';
  }

  @override
  String toString() => 'ShellResult($exitCode, ${output.length} chars${truncated ? ', truncated' : ''})';
}

/// A failure a command reports as `name: message` on stderr.
class CommandError implements Exception {
  const CommandError(this.message, [this.exitCode = 1]);
  final String message;
  final int exitCode;

  @override
  String toString() => message;
}

/// Resolves [path] against [cwd] inside [fs]. Host paths under the disk root
/// (`/Users/me/repo/lib`) are mapped back into the workspace.
String resolveShellPath(Vfs fs, String cwd, String path) {
  var p = path;
  var host = fs.hostRoot;
  if (host != null && host.length > 1) {
    while (host!.endsWith('/') && host.length > 1) {
      host = host.substring(0, host.length - 1);
    }
    if (p == host) {
      p = '/';
    } else if (p.startsWith('$host/')) {
      p = p.substring(host.length);
    }
  }
  return VfsPath.resolve(cwd, p);
}

/// Everything a command can see: the filesystem, its working directory,
/// environment, input and output streams.
class ShellContext {
  ShellContext({
    required this.fs,
    required this.cwd,
    required this.env,
    this.stdin = '',
    required this.stdout,
    required this.stderr,
    this._isCancelled,
    this._runner,
    this._commandNames,
  });

  final Vfs fs;

  /// Workspace-relative working directory; `''` is the root. `cd` sets it.
  String cwd;
  final Map<String, String> env;
  final String stdin;
  final StringSink stdout;
  final StringSink stderr;
  final bool Function()? _isCancelled;
  final ShellRunner? _runner;
  final Iterable<String> Function()? _commandNames;

  /// [path] as a workspace-relative path; `..` never climbs above the root.
  String resolve(String path) => resolveShellPath(fs, cwd, path);

  /// True once the run was cancelled or timed out; long loops should stop.
  bool get cancelled => _isCancelled?.call() ?? false;

  /// Names of every command the shell knows.
  Iterable<String> get commandNames => _commandNames?.call() ?? const [];

  /// Runs another command (builtin, registered or fallback) from this one.
  Future<int> run(
    List<String> argv, {
    String stdin = '',
    StringSink? stdout,
    StringSink? stderr,
    Map<String, String>? env,
  }) {
    final r = _runner;
    if (r == null) throw const CommandError('cannot run nested commands here');
    return r(this, argv, stdin: stdin, stdout: stdout, stderr: stderr, env: env);
  }
}

/// A [StringSink] built on a single [add] method.
abstract class SinkBase implements StringSink {
  /// Receives every piece of text written.
  void add(String s);

  @override
  void write(Object? obj) => add('$obj');

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) => add(objects.join(separator));

  @override
  void writeCharCode(int charCode) => add(String.fromCharCode(charCode));

  @override
  void writeln([Object? obj = '']) => add('$obj\n');
}

/// Discards everything (`/dev/null`).
class NullSink extends SinkBase {
  @override
  void add(String s) {}
}
