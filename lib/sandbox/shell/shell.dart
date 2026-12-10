/// A sandboxed, pure-Dart POSIX-like shell that works only through a [Vfs].
///
/// It needs no processes, so it runs anywhere Dart does (including iOS):
/// commands such as `grep`, `sed` and `find` are implemented in Dart over the
/// virtual filesystem, and `..` can never escape the workspace root.
library;

import 'dart:async';

import '../vfs.dart';
import 'ast.dart';
import 'commands/builtins.dart';
import 'context.dart';
import 'interpreter.dart';
import 'parser.dart';

export 'ast.dart' show ShellSyntaxError;
export 'context.dart' show CommandError, NullSink, ShellCommand, ShellContext, ShellResult, ShellRunner, SinkBase;

/// Collects stdout and stderr up to a size cap, remembering their order.
class _Capture {
  _Capture(this.max);
  final int max;
  int _used = 0;
  int _dropped = 0;
  bool closed = false;
  final _out = StringBuffer();
  final _err = StringBuffer();
  final _all = StringBuffer();

  late final StringSink stdout = _Channel(this, _out);
  late final StringSink stderr = _Channel(this, _err);

  void add(StringBuffer target, String s, {bool force = false}) {
    if (closed && !force) return;
    if (force) {
      target.write(s);
      _all.write(s);
      return;
    }
    final room = max - _used;
    if (s.length <= room) {
      target.write(s);
      _all.write(s);
      _used += s.length;
      return;
    }
    if (room > 0) {
      final part = s.substring(0, room);
      target.write(part);
      _all.write(part);
    }
    _dropped += s.length - (room > 0 ? room : 0);
    _used = max;
  }

  ShellResult result(int code) {
    var out = _out.toString();
    var all = _all.toString();
    final truncated = _dropped > 0;
    if (truncated) {
      final note = '${all.endsWith('\n') ? '' : '\n'}… output truncated ($_dropped more characters not shown)\n';
      out += note;
      all += note;
    }
    return ShellResult(exitCode: code, stdout: out, stderr: _err.toString(), truncated: truncated, combined: all);
  }
}

class _Channel extends SinkBase {
  _Channel(this.capture, this.target);
  final _Capture capture;
  final StringBuffer target;

  @override
  void add(String s) => capture.add(target, s);
}

/// A POSIX-like shell over a [Vfs]. The working directory, environment and
/// shell functions persist across [run] calls.
class SandboxShell {
  SandboxShell(this.fs, {String cwd = '', Map<String, String>? env, Map<String, ShellCommand> extraCommands = const {}})
    : cwd = VfsPath.normalize(cwd),
      env = {
        'HOME': '/',
        'PATH': '/usr/local/bin:/usr/bin:/bin',
        'SHELL': '/bin/sh',
        'TERM': 'dumb',
        'USER': 'agent',
        'LANG': 'C.UTF-8',
        ...?env,
      } {
    _registry.commands.addAll(builtinCommands());
    extraCommands.forEach(register);
    this.env['PWD'] = VfsPath.display(this.cwd);
  }

  final Vfs fs;

  /// Workspace-relative working directory (`''` is the root).
  String cwd;
  final Map<String, String> env;
  final CommandRegistry _registry = CommandRegistry();
  RunControl? _active;

  /// Called for unknown commands as `fallback(ctx, [name, ...args])`. When
  /// null, unknown commands fail with status 127.
  ShellCommand? get fallback => _registry.fallback;
  set fallback(ShellCommand? value) => _registry.fallback = value;

  /// Every command name the shell can run, sorted.
  Iterable<String> get commandNames => _registry.names;

  /// Adds or replaces a command; it takes precedence over any builtin.
  void register(String name, ShellCommand command) {
    _registry.commands[name] = command;
    _registry.overridden.add(name);
  }

  /// Runs [commandLine]. Output beyond [maxOutput] characters is dropped and
  /// flagged with [ShellResult.truncated]; after [timeout] the run stops with
  /// status 124. Syntax errors give status 2.
  Future<ShellResult> run(
    String commandLine, {
    Duration timeout = const Duration(seconds: 60),
    int maxOutput = 64 * 1024,
  }) async {
    final capture = _Capture(maxOutput);
    final Node program;
    try {
      program = Parser.parse(commandLine);
    } on ShellSyntaxError catch (e) {
      capture.add(capture._err, 'sh: ${e.message}\n');
      return capture.result(2);
    }
    final control = RunControl(timeout);
    _active = control;
    final abort = Completer<int>();
    final timer = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete(124);
    });
    control.onCancel = () {
      if (!abort.isCompleted) abort.complete(130);
    };
    final frame = Frame(cwd, env);
    final interpreter = Interpreter(fs: fs, registry: _registry, control: control);
    int code;
    try {
      code = await Future.any([
        interpreter.runTop(program, frame, Io(ShellInput(''), capture.stdout, capture.stderr)),
        abort.future,
      ]);
    } finally {
      timer.cancel();
      control.finished = true;
      if (identical(_active, control)) _active = null;
    }
    if (control.cancelled) {
      code = 130;
      capture.add(capture._err, '\nsh: cancelled\n', force: true);
    } else if (code == 124 && control.timedOut) {
      capture.add(capture._err, '\nsh: command timed out after ${_describe(timeout)}\n', force: true);
    }
    capture.closed = true;
    cwd = frame.cwd;
    env['PWD'] = VfsPath.display(cwd);
    return capture.result(code);
  }

  /// Stops the command currently running, if any (it exits with 130).
  void cancel() {
    final c = _active;
    if (c == null) return;
    c.cancelled = true;
    c.onCancel?.call();
  }

  static String _describe(Duration d) => d.inMilliseconds % 1000 == 0 ? '${d.inSeconds}s' : '${d.inMilliseconds}ms';
}
