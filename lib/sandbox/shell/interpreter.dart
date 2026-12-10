/// Executes parsed shell programs: expansion, redirection, control flow.
library;

import 'dart:async';

import '../vfs.dart';
import 'arith.dart';
import 'ast.dart';
import 'context.dart';
import 'glob.dart';
import 'lexer.dart';
import 'parser.dart';

/// The commands, functions and fallback a shell dispatches to.
class CommandRegistry {
  final Map<String, ShellCommand> commands = {};

  /// Names registered by the embedder; these win over interpreter builtins.
  final Set<String> overridden = {};
  final Map<String, Node> functions = {};
  ShellCommand? fallback;

  /// Every runnable name, sorted.
  List<String> get names => {...commands.keys, ...Interpreter.specials, ...functions.keys}.toList()..sort();
}

/// Variables, working directory and positional parameters of one scope.
class Frame {
  Frame(this.cwd, this.vars, [this.positional = const []]);
  String cwd;
  final Map<String, String> vars;
  List<String> positional;

  /// A subshell's scope: changes do not leak back.
  Frame copy() => Frame(cwd, Map.of(vars), positional);
}

/// Standard input shared by the commands of a compound command, so `read`
/// can consume it line by line.
class ShellInput {
  ShellInput(this.data);
  final String data;
  int pos = 0;

  /// The unread remainder.
  String get rest => pos == 0 ? data : data.substring(pos);

  /// Consumes one line; null at end of input. [complete] is false when the
  /// line had no trailing newline.
  (String, bool)? readLine() {
    if (pos >= data.length) return null;
    final nl = data.indexOf('\n', pos);
    if (nl < 0) {
      final line = data.substring(pos);
      pos = data.length;
      return (line, false);
    }
    final line = data.substring(pos, nl);
    pos = nl + 1;
    return (line, true);
  }
}

/// The three standard streams of a command.
class Io {
  const Io(this.stdin, this.out, this.err);
  final ShellInput stdin;
  final StringSink out;
  final StringSink err;
}

/// Shared cancellation and timeout state for one run.
class RunControl {
  RunControl(this.timeout);
  final Duration timeout;
  final Stopwatch watch = Stopwatch()..start();
  bool cancelled = false;
  bool finished = false;
  void Function()? onCancel;

  bool get timedOut => watch.elapsed >= timeout;

  /// True once work should stop for any reason.
  bool get stop => cancelled || finished || timedOut;
}

sealed class _Signal implements Exception {
  const _Signal();
}

final class _ExitSignal extends _Signal {
  const _ExitSignal(this.code);
  final int code;
}

final class _ReturnSignal extends _Signal {
  const _ReturnSignal(this.code);
  final int code;
}

final class _LoopSignal extends _Signal {
  const _LoopSignal({required this.isBreak, required this.levels});
  final bool isBreak;
  final int levels;
}

final class _AbortSignal extends _Signal {
  const _AbortSignal();
}

class _ExpansionError implements Exception {
  const _ExpansionError(this.message);
  final String message;
}

class _Field {
  final text = StringBuffer();
  final pattern = StringBuffer();
  bool glob = false;
  bool keep = false;
}

class _FileTarget {
  _FileTarget(this.path, this.prefix);
  final String path;
  final String prefix;
  final buffer = StringBuffer();
}

/// Walks a [Node] tree, dispatching commands through a [CommandRegistry].
class Interpreter {
  Interpreter({required this.fs, required this.registry, required this.control});

  final Vfs fs;
  final CommandRegistry registry;
  final RunControl control;

  /// Builtins implemented here because they need the interpreter's state.
  static const specials = {
    'set', 'exit', 'source', '.', 'eval', 'sh', 'bash', 'read', 'break', 'continue', 'return', //
    'exec', 'command', 'type', 'local', 'shift',
  };

  int _status = 0;
  int? _subStatus;
  bool _errexit = false;
  bool _pipefail = false;
  int _condDepth = 0;
  int _ticks = 0;

  /// Runs [program] in [frame], turning control-flow signals into a status.
  Future<int> runTop(Node program, Frame frame, Io io) async {
    try {
      return await exec(program, frame, io);
    } on _ExitSignal catch (e) {
      return e.code;
    } on _ReturnSignal catch (e) {
      return e.code;
    } on _LoopSignal {
      return 0;
    } on _AbortSignal {
      return control.cancelled ? 130 : 124;
    } catch (e) {
      io.err.writeln('sh: internal error: $e');
      return 1;
    }
  }

  Future<void> _tick() async {
    if (control.stop) throw const _AbortSignal();
    if (++_ticks % 64 == 0) {
      await Future<void>.delayed(Duration.zero);
      if (control.stop) throw const _AbortSignal();
    }
  }

  Future<int> _cond(Future<int> Function() body) async {
    _condDepth++;
    try {
      return await body();
    } finally {
      _condDepth--;
    }
  }

  /// Executes [node] and records its status as `$?`.
  Future<int> exec(Node node, Frame f, Io io) async {
    int s;
    try {
      s = switch (node) {
        SimpleCommand() => await _simple(node, f, io),
        Pipeline() => await _pipeline(node, f, io),
        AndOr() => await _andOr(node, f, io),
        Sequence() => await _sequence(node, f, io),
        Subshell() => await _redirected(node.redirects, f, io, (io2) => _subshell(node.body, f, io2)),
        Group() => await _redirected(node.redirects, f, io, (io2) => exec(node.body, f, io2)),
        IfNode() => await _redirected(node.redirects, f, io, (io2) => _if(node, f, io2)),
        ForNode() => await _redirected(node.redirects, f, io, (io2) => _for(node, f, io2)),
        ArithForNode() => await _redirected(node.redirects, f, io, (io2) => _arithFor(node, f, io2)),
        WhileNode() => await _redirected(node.redirects, f, io, (io2) => _while(node, f, io2)),
        CaseNode() => await _redirected(node.redirects, f, io, (io2) => _case(node, f, io2)),
        ArithCommand() => await _arith(node.expr, f, io) != 0 ? 0 : 1,
        FunctionDef() => _define(node),
      };
    } on _ExpansionError catch (e) {
      io.err.writeln('sh: ${e.message}');
      s = 1;
    }
    _status = s;
    return s;
  }

  int _define(FunctionDef node) {
    registry.functions[node.name] = node.body;
    return 0;
  }

  Future<int> _sequence(Sequence node, Frame f, Io io) async {
    var s = 0;
    for (final item in node.items) {
      s = await exec(item, f, io);
      final exempt = item is AndOr || (item is Pipeline && item.negated);
      if (_errexit && s != 0 && _condDepth == 0 && !exempt) throw _ExitSignal(s);
    }
    return s;
  }

  Future<int> _andOr(AndOr node, Frame f, Io io) async {
    var s = await _cond(() => exec(node.first, f, io));
    for (var i = 0; i < node.rest.length; i++) {
      final (op, next) = node.rest[i];
      if ((op == '&&') != (s == 0)) continue;
      s = i == node.rest.length - 1 ? await exec(next, f, io) : await _cond(() => exec(next, f, io));
    }
    return s;
  }

  Future<int> _pipeline(Pipeline node, Frame f, Io io) async {
    Future<int> run() async {
      if (node.commands.length == 1) return exec(node.commands.first, f, io);
      var input = io.stdin;
      final statuses = <int>[];
      for (var i = 0; i < node.commands.length; i++) {
        final last = i == node.commands.length - 1;
        final out = last ? io.out : StringBuffer();
        statuses.add(await _subshell(node.commands[i], f, Io(input, out, io.err)));
        if (!last) input = ShellInput(out.toString());
      }
      if (_pipefail) return statuses.lastWhere((s) => s != 0, orElse: () => 0);
      return statuses.last;
    }

    if (!node.negated) return run();
    final s = await _cond(run);
    return s == 0 ? 1 : 0;
  }

  Future<int> _subshell(Node body, Frame f, Io io) async {
    try {
      return await exec(body, f.copy(), io);
    } on _ExitSignal catch (e) {
      return e.code;
    } on _ReturnSignal catch (e) {
      return e.code;
    } on _LoopSignal {
      return 0;
    }
  }

  Future<int> _case(CaseNode node, Frame f, Io io) async {
    final value = await _expandString(node.word, f, io);
    for (final (patterns, body) in node.items) {
      for (final p in patterns) {
        if (globMatch(await _expandPattern(p, f, io), value)) return exec(body, f, io);
      }
    }
    return 0;
  }

  Future<int> _if(IfNode node, Frame f, Io io) async {
    for (final (cond, body) in node.clauses) {
      if (await _cond(() => exec(cond, f, io)) == 0) return exec(body, f, io);
    }
    final e = node.elseBody;
    return e == null ? 0 : exec(e, f, io);
  }

  /// Runs one loop iteration; returns false when the loop should stop.
  Future<(int, bool)> _iteration(Node body, Frame f, Io io) async {
    try {
      return (await exec(body, f, io), true);
    } on _LoopSignal catch (e) {
      if (e.levels > 1) throw _LoopSignal(isBreak: e.isBreak, levels: e.levels - 1);
      return (_status, !e.isBreak);
    }
  }

  Future<int> _for(ForNode node, Frame f, Io io) async {
    final items = node.items == null ? f.positional : [for (final w in node.items!) ...await expandWord(w, f, io)];
    var s = 0;
    for (final v in items) {
      await _tick();
      f.vars[node.name] = v;
      final (st, go) = await _iteration(node.body, f, io);
      s = st;
      if (!go) break;
    }
    return s;
  }

  Future<int> _arithFor(ArithForNode node, Frame f, Io io) async {
    var s = 0;
    await _arith(node.init, f, io);
    while (true) {
      await _tick();
      if (node.cond.trim().isNotEmpty && await _arith(node.cond, f, io) == 0) break;
      final (st, go) = await _iteration(node.body, f, io);
      s = st;
      if (!go) break;
      await _arith(node.step, f, io);
    }
    return s;
  }

  Future<int> _while(WhileNode node, Frame f, Io io) async {
    var s = 0;
    while (true) {
      await _tick();
      final c = await _cond(() => exec(node.cond, f, io));
      if ((c == 0) == node.until) break;
      final (st, go) = await _iteration(node.body, f, io);
      s = st;
      if (!go) break;
    }
    return s;
  }

  Future<int> _simple(SimpleCommand c, Frame f, Io io) async {
    await _tick();
    _subStatus = null;
    final argv = <String>[];
    for (final w in c.words) {
      if (c.literalArgs) {
        argv.add(await _expandString(w, f, io));
      } else {
        argv.addAll(await expandWord(w, f, io));
      }
    }
    final assigns = <String, String>{};
    for (final a in c.assignments) {
      var v = await _expandString(a.value, f, io);
      if (a.append) v = (assigns[a.name] ?? f.vars[a.name] ?? '') + v;
      assigns[a.name] = v;
    }
    if (argv.isEmpty) {
      f.vars.addAll(assigns);
      final sub = _subStatus ?? 0;
      if (c.redirects.isEmpty) return sub;
      final r = await _redirected(c.redirects, f, io, (_) async => 0);
      return r != 0 ? r : sub;
    }
    return _redirected(c.redirects, f, io, (io2) => _invoke(argv, assigns, f, io2));
  }

  /// Names of everything runnable, for `which`, `help` and `type`.
  Iterable<String> commandNames() => registry.names;

  ShellContext _context(String cwd, Map<String, String> env, Io io) => ShellContext(
    fs: fs,
    cwd: cwd,
    env: env,
    stdin: io.stdin.rest,
    stdout: io.out,
    stderr: io.err,
    isCancelled: () => control.stop,
    runner: _runNested,
    commandNames: commandNames,
  );

  Future<int> _runNested(
    ShellContext parent,
    List<String> argv, {
    String stdin = '',
    StringSink? stdout,
    StringSink? stderr,
    Map<String, String>? env,
  }) async {
    if (argv.isEmpty) return 0;
    final f = Frame(parent.cwd, env ?? parent.env);
    return _invoke(argv, const {}, f, Io(ShellInput(stdin), stdout ?? parent.stdout, stderr ?? parent.stderr));
  }

  Future<int> _invoke(List<String> argv, Map<String, String> assigns, Frame f, Io io) async {
    var name = argv.first;
    final args = argv.sublist(1);
    // `/usr/bin/grep` and friends name the builtin of the same basename.
    final bin = RegExp(r'^/(?:usr/(?:local/)?)?bin/([^/]+)$').firstMatch(name);
    if (bin != null && registry.names.contains(bin[1])) name = bin[1]!;
    final fn = registry.functions[name];
    if (fn != null && !registry.overridden.contains(name)) return _callFunction(fn, args, f, io);
    if (specials.contains(name) && !registry.overridden.contains(name)) {
      return _special(name, args, assigns, f, io);
    }
    final env = assigns.isEmpty ? f.vars : {...f.vars, ...assigns};
    final ctx = _context(f.cwd, env, io);
    final cmd = registry.commands[name];
    int status;
    try {
      if (cmd != null) {
        status = await cmd(ctx, args);
      } else if (registry.fallback case final fallback?) {
        status = await fallback(ctx, [name, ...args]);
      } else {
        io.err.writeln('sh: $name: command not found');
        status = 127;
      }
    } on _Signal {
      rethrow;
    } on CommandError catch (e) {
      io.err.writeln('$name: ${e.message}');
      status = e.exitCode;
    } on VfsException catch (e) {
      io.err.writeln('$name: ${e.message}');
      status = 1;
    } on FormatException catch (e) {
      io.err.writeln('$name: ${e.message}');
      status = 2;
    } catch (e) {
      io.err.writeln('$name: $e');
      status = 1;
    }
    f.cwd = ctx.cwd;
    if (control.stop) throw const _AbortSignal();
    return status;
  }

  Future<int> _callFunction(Node body, List<String> args, Frame f, Io io) async {
    final saved = f.positional;
    f.positional = args;
    try {
      return await exec(body, f, io);
    } on _ReturnSignal catch (e) {
      return e.code;
    } finally {
      f.positional = saved;
    }
  }

  Future<int> _runSource(String src, Frame f, Io io, String name) async {
    final Node node;
    try {
      node = Parser.parse(src);
    } on ShellSyntaxError catch (e) {
      io.err.writeln('$name: ${e.message}');
      return 2;
    }
    return exec(node, f, io);
  }

  Future<int> _special(String name, List<String> args, Map<String, String> assigns, Frame f, Io io) async {
    switch (name) {
      case 'exit':
        final code = args.isEmpty ? _status : int.tryParse(args.first);
        if (code == null) {
          io.err.writeln('sh: exit: ${args.first}: numeric argument required');
          throw const _ExitSignal(2);
        }
        throw _ExitSignal(code & 0xff);
      case 'return':
        throw _ReturnSignal(args.isEmpty ? _status : (int.tryParse(args.first) ?? 2) & 0xff);
      case 'break' || 'continue':
        final n = args.isEmpty ? 1 : int.tryParse(args.first) ?? 1;
        throw _LoopSignal(isBreak: name == 'break', levels: n < 1 ? 1 : n);
      case 'set':
        return _set(args, f, io);
      case 'source' || '.':
        if (args.isEmpty) {
          io.err.writeln('sh: $name: filename argument required');
          return 2;
        }
        final text = await _readFile(args.first, f.cwd);
        if (text == null) {
          io.err.writeln('sh: $name: ${args.first}: No such file or directory');
          return 1;
        }
        final saved = f.positional;
        if (args.length > 1) f.positional = args.sublist(1);
        try {
          return await _runSource(text, f, io, 'sh: ${args.first}');
        } on _ReturnSignal catch (e) {
          return e.code;
        } finally {
          f.positional = saved;
        }
      case 'eval':
        return _runSource(args.join(' '), f, io, 'sh: eval');
      case 'sh' || 'bash':
        return _shell(name, args, f, io);
      case 'read':
        return _read(args, assigns, f, io);
      case 'exec':
        return args.isEmpty ? 0 : _invoke(args, assigns, f, io);
      case 'command':
        if (args.isNotEmpty && (args.first == '-v' || args.first == '-V')) {
          var s = 0;
          for (final n in args.skip(1)) {
            if (registry.names.contains(n)) {
              io.out.writeln(args.first == '-v' ? n : '$n is a shell builtin');
            } else {
              s = 1;
            }
          }
          return s;
        }
        return args.isEmpty ? 0 : _invoke(args, assigns, f, io);
      case 'type':
        var s = 0;
        for (final n in args.where((a) => !a.startsWith('-'))) {
          if (registry.functions.containsKey(n)) {
            io.out.writeln('$n is a function');
          } else if (registry.names.contains(n)) {
            io.out.writeln('$n is a shell builtin');
          } else {
            io.err.writeln('sh: type: $n: not found');
            s = 1;
          }
        }
        return s;
      case 'local':
        for (final a in args) {
          final eq = a.indexOf('=');
          if (eq < 0) {
            f.vars.putIfAbsent(a, () => '');
          } else {
            f.vars[a.substring(0, eq)] = a.substring(eq + 1);
          }
        }
        return 0;
      case 'shift':
        final n = args.isEmpty ? 1 : int.tryParse(args.first) ?? 1;
        if (n > f.positional.length) return 1;
        f.positional = f.positional.sublist(n);
        return 0;
    }
    return 127;
  }

  int _set(List<String> args, Frame f, Io io) {
    if (args.isEmpty) {
      final keys = f.vars.keys.toList()..sort();
      for (final k in keys) {
        io.out.writeln("$k='${f.vars[k]!.replaceAll("'", r"'\''")}'");
      }
      return 0;
    }
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (a == '--') {
        f.positional = args.sublist(i + 1);
        return 0;
      }
      if ((a.startsWith('-') || a.startsWith('+')) && a.length > 1) {
        final on = a.startsWith('-');
        for (final ch in a.substring(1).split('')) {
          if (ch == 'e') _errexit = on;
          if (ch == 'o' && i + 1 < args.length) {
            final opt = args[++i];
            if (opt == 'pipefail') _pipefail = on;
            if (opt == 'errexit') _errexit = on;
          }
        }
        continue;
      }
      f.positional = args.sublist(i);
      return 0;
    }
    return 0;
  }

  Future<int> _shell(String name, List<String> args, Frame f, Io io) async {
    String? script;
    var i = 0;
    var errexit = _errexit;
    while (i < args.length && args[i].startsWith('-') && args[i].length > 1) {
      final a = args[i++];
      if (a.startsWith('--')) continue;
      if (a == '-c') {
        if (i >= args.length) {
          io.err.writeln('$name: -c: option requires an argument');
          return 2;
        }
        script = args[i++];
        break;
      }
      if (a.contains('e')) errexit = true;
      if (a.contains('c')) {
        if (i >= args.length) {
          io.err.writeln('$name: -c: option requires an argument');
          return 2;
        }
        script = args[i++];
        break;
      }
    }
    final sub = f.copy();
    if (script == null) {
      if (i < args.length) {
        script = await _readFile(args[i], f.cwd);
        if (script == null) {
          io.err.writeln('$name: ${args[i]}: No such file or directory');
          return 127;
        }
        sub.positional = args.sublist(i + 1);
      } else {
        script = io.stdin.rest;
      }
    } else {
      sub.positional = i + 1 < args.length ? args.sublist(i + 1) : const [];
    }
    final savedE = _errexit;
    final savedP = _pipefail;
    _errexit = errexit;
    try {
      return await _runSource(script, sub, Io(ShellInput(''), io.out, io.err), name);
    } on _ExitSignal catch (e) {
      return e.code;
    } on _ReturnSignal catch (e) {
      return e.code;
    } on _LoopSignal {
      return 0;
    } finally {
      _errexit = savedE;
      _pipefail = savedP;
    }
  }

  int _read(List<String> args, Map<String, String> assigns, Frame f, Io io) {
    var raw = false;
    final names = <String>[];
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (a.startsWith('-') && a.length > 1) {
        if (a.contains('r')) raw = true;
        if (a.contains('p') || a.contains('t') || a.contains('d') || a.contains('n') || a.contains('u')) i++;
        continue;
      }
      names.add(a);
    }
    if (names.isEmpty) names.add('REPLY');
    final got = io.stdin.readLine();
    if (got == null) {
      for (final n in names) {
        f.vars[n] = '';
      }
      return 1;
    }
    var (line, complete) = got;
    if (!raw) {
      while (line.endsWith(r'\') && !line.endsWith(r'\\')) {
        final next = io.stdin.readLine();
        line = line.substring(0, line.length - 1);
        if (next == null) break;
        line += next.$1;
        complete = next.$2;
      }
      line = line.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!);
    }
    final ifs = assigns['IFS'] ?? f.vars['IFS'] ?? ' \t\n';
    if (names.length == 1 && names.first == 'REPLY') {
      f.vars['REPLY'] = line;
    } else if (ifs.isEmpty) {
      f.vars[names.first] = line;
      for (final n in names.skip(1)) {
        f.vars[n] = '';
      }
    } else {
      final ws = ifs.split('').where((c) => ' \t\n'.contains(c)).join();
      final trimmed = ws.isEmpty
          ? line
          : line.replaceAll(RegExp('^[${RegExp.escape(ws)}]+|[${RegExp.escape(ws)}]+\$'), '');
      final sep = RegExp('[${RegExp.escape(ifs)}]+');
      var rest = trimmed;
      for (var i = 0; i < names.length; i++) {
        if (i == names.length - 1) {
          f.vars[names[i]] = rest;
          break;
        }
        final m = sep.firstMatch(rest);
        if (m == null) {
          f.vars[names[i]] = rest;
          rest = '';
        } else {
          f.vars[names[i]] = rest.substring(0, m.start);
          rest = rest.substring(m.end);
        }
      }
    }
    return complete ? 0 : 1;
  }

  Future<String?> _readFile(String name, String cwd) async {
    final path = resolveShellPath(fs, cwd, name);
    final st = await fs.stat(path);
    if (st == null || st.isDir) return null;
    return fs.readText(path);
  }

  // ---------------------------------------------------------------------------
  // Redirections

  Future<int> _redirected(List<Redirect> rs, Frame f, Io io, Future<int> Function(Io) body) async {
    if (rs.isEmpty) return body(io);
    var stdin = io.stdin;
    var out = io.out;
    var err = io.err;
    final files = <_FileTarget>[];
    try {
      for (final r in rs) {
        switch (r.op) {
          case '<':
            final name = await _expandString(r.target!, f, io);
            final String? text;
            if (name == '/dev/null') {
              text = '';
            } else if (name == '/dev/stdin') {
              text = stdin.rest;
            } else {
              text = await _readFile(name, f.cwd);
            }
            if (text == null) {
              io.err.writeln('sh: $name: No such file or directory');
              return 1;
            }
            stdin = ShellInput(text);
          case '<<' || '<<-':
            final doc = r.hereDoc!;
            stdin = ShellInput(doc.expand ? await _expandString(Lexer.parseHereDoc(doc.body), f, io) : doc.body);
          case '<<<':
            stdin = ShellInput('${await _expandString(r.target!, f, io)}\n');
          case '<&':
            break;
          case '>&' || '>' || '>|' || '>>' || '&>' || '&>>':
            final name = await _expandString(r.target!, f, io);
            final fd = r.fd ?? 1;
            if (r.op == '>&' && (name == '1' || name == '2' || name == '-')) {
              final StringSink target = switch (name) {
                '1' => out,
                '2' => err,
                _ => NullSink(),
              };
              if (fd == 1) out = target;
              if (fd == 2) err = target;
              continue;
            }
            final sink = await _openSink(name, f.cwd, append: r.op.endsWith('>>'), files: files, out: out, err: err);
            if (sink == null) {
              io.err.writeln('sh: $name: ${_openError ?? 'cannot open'}');
              return 1;
            }
            if (r.op.startsWith('&') || (r.op == '>&' && r.fd == null)) {
              out = sink;
              err = sink;
            } else if (fd == 1) {
              out = sink;
            } else if (fd == 2) {
              err = sink;
            }
        }
      }
      return await body(Io(stdin, out, err));
    } finally {
      for (final t in files) {
        await fs.writeText(t.path, '${t.prefix}${t.buffer}');
      }
    }
  }

  String? _openError;

  Future<StringSink?> _openSink(
    String name,
    String cwd, {
    required bool append,
    required List<_FileTarget> files,
    required StringSink out,
    required StringSink err,
  }) async {
    switch (name) {
      case '/dev/null':
        return NullSink();
      case '/dev/stdout' || '/dev/tty' || '/dev/fd/1':
        return out;
      case '/dev/stderr' || '/dev/fd/2':
        return err;
    }
    final path = resolveShellPath(fs, cwd, name);
    final st = path.isEmpty ? null : await fs.stat(path);
    if (path.isEmpty || (st?.isDir ?? false)) {
      _openError = 'Is a directory';
      return null;
    }
    final parent = await fs.stat(VfsPath.dirname(path));
    if (parent == null || !parent.isDir) {
      _openError = 'No such file or directory';
      return null;
    }
    var prefix = '';
    if (append) {
      prefix = await fs.readText(path) ?? '';
    } else {
      await fs.writeText(path, '');
    }
    final t = _FileTarget(path, prefix);
    files.add(t);
    return t.buffer;
  }

  // ---------------------------------------------------------------------------
  // Expansion

  /// Expands [w] into fields: parameters, command substitution, arithmetic,
  /// field splitting, brace expansion and globbing.
  Future<List<String>> expandWord(Word w, Frame f, Io io) async {
    final out = <String>[];
    for (final word in _expandBraces(w)) {
      for (final field in await _fields(word, f, io, split: true)) {
        if (field.glob) {
          final matches = await expandGlob(fs, f.cwd, field.pattern.toString());
          if (matches.isNotEmpty) {
            out.addAll(matches);
            continue;
          }
        }
        out.add(field.text.toString());
      }
    }
    return out;
  }

  List<Word> _expandBraces(Word w) {
    for (var i = 0; i < w.parts.length; i++) {
      final p = w.parts[i];
      if (p is LiteralPart && !p.quoted && p.text.contains('{')) {
        final alts = braceExpand(p.text);
        if (alts.length == 1 && alts.first == p.text) continue;
        return [
          for (final a in alts)
            ..._expandBraces(Word([...w.parts.sublist(0, i), LiteralPart(a), ...w.parts.sublist(i + 1)])),
        ];
      }
    }
    return [w];
  }

  Future<String> _expandString(Word w, Frame f, Io io) async {
    final fields = await _fields(w, f, io, split: false);
    return fields.map((x) => x.text.toString()).join(' ');
  }

  /// The glob pattern for [w]: quoted parts are escaped.
  Future<String> _expandPattern(Word w, Frame f, Io io) async {
    final fields = await _fields(w, f, io, split: false);
    return fields.map((x) => x.pattern.toString()).join(' ');
  }

  Future<List<_Field>> _fields(Word w, Frame f, Io io, {required bool split}) async {
    final fields = <_Field>[];
    var cur = _Field();
    void lit(String s, bool quoted) {
      cur.text.write(s);
      if (quoted) {
        cur.pattern.write(escapeGlob(s));
        cur.keep = true;
      } else {
        cur.pattern.write(s);
        if (split && hasGlobMeta(s)) cur.glob = true;
      }
    }

    void expanded(String s, bool quoted) {
      if (quoted || !split) {
        lit(s, quoted);
        return;
      }
      final ifs = f.vars['IFS'] ?? ' \t\n';
      if (ifs.isEmpty) {
        lit(s, false);
        return;
      }
      final b = StringBuffer();
      for (var i = 0; i < s.length; i++) {
        final ch = s[i];
        if (ifs.contains(ch)) {
          if (b.isNotEmpty) {
            lit(b.toString(), false);
            b.clear();
          }
          if (cur.text.isNotEmpty || cur.keep) {
            fields.add(cur);
            cur = _Field();
          }
        } else {
          b.write(ch);
        }
      }
      if (b.isNotEmpty) lit(b.toString(), false);
    }

    for (final p in w.parts) {
      switch (p) {
        case LiteralPart():
          lit(p.text, p.quoted);
        case ParamPart(expr: '@', quoted: true):
          for (var i = 0; i < f.positional.length; i++) {
            if (i > 0) {
              fields.add(cur);
              cur = _Field();
            }
            lit(f.positional[i], true);
          }
        case ParamPart():
          expanded(await _param(p.expr, f, io), p.quoted);
        case CommandSubPart():
          expanded(await _commandSub(p.source, f, io), p.quoted);
        case ArithPart():
          expanded('${await _arith(p.expr, f, io)}', p.quoted);
      }
    }
    if (cur.text.isNotEmpty || cur.keep || (!split && fields.isEmpty)) fields.add(cur);
    return fields;
  }

  static final _paramRe = RegExp(r'^([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[?$#@*!-])');

  String? _get(String name, Frame f) {
    switch (name) {
      case '?':
        return '$_status';
      case r'$':
        return '4242';
      case '#':
        return '${f.positional.length}';
      case '@' || '*':
        return f.positional.join(' ');
      case '0':
        return 'sh';
      case '!' || '-':
        return '';
    }
    final idx = int.tryParse(name);
    if (idx != null) return idx >= 1 && idx <= f.positional.length ? f.positional[idx - 1] : null;
    return f.vars[name];
  }

  Future<String> _param(String expr, Frame f, Io io) async {
    if (expr.length > 1 && expr.startsWith('#') && _paramRe.firstMatch(expr.substring(1))?.end == expr.length - 1) {
      return '${(_get(expr.substring(1), f) ?? '').length}';
    }
    final m = _paramRe.firstMatch(expr);
    if (m == null) throw _ExpansionError('\${$expr}: bad substitution');
    final name = m[1]!;
    final op = expr.substring(m.end);
    final v = _get(name, f);
    if (op.isEmpty) return v ?? '';
    Future<String> word(String s) => _expandString(Lexer.parseOperand(s), f, io);
    final colon = op.startsWith(':') && op.length > 1 && '-=+?'.contains(op[1]);
    final kind = colon ? op[1] : op[0];
    if (colon || '-=+?'.contains(kind)) {
      final rest = op.substring(colon ? 2 : 1);
      final unset = colon ? (v == null || v.isEmpty) : v == null;
      switch (kind) {
        case '-':
          return unset ? await word(rest) : v;
        case '=':
          if (!unset) return v;
          final nv = await word(rest);
          f.vars[name] = nv;
          return nv;
        case '+':
          return unset ? '' : await word(rest);
        case '?':
          if (!unset) return v;
          final msg = await word(rest);
          throw _ExpansionError('$name: ${msg.isEmpty ? 'parameter null or not set' : msg}');
      }
    }
    final value = v ?? '';
    if (op.startsWith('#') || op.startsWith('%')) {
      final longest = op.length > 1 && op[1] == op[0];
      final re = globRegExp(await _expandPattern(Lexer.parseOperand(op.substring(longest ? 2 : 1)), f, io));
      if (op[0] == '#') {
        for (var i = longest ? value.length : 0; longest ? i >= 0 : i <= value.length; i += longest ? -1 : 1) {
          if (re.hasMatch(value.substring(0, i))) return value.substring(i);
        }
      } else {
        for (var i = longest ? 0 : value.length; longest ? i <= value.length : i >= 0; i += longest ? 1 : -1) {
          if (re.hasMatch(value.substring(i))) return value.substring(0, i);
        }
      }
      return value;
    }
    if (op.startsWith('/')) return _replace(value, op, f, io);
    if (op.startsWith(':')) {
      final parts = op.substring(1).split(':');
      var off = await _arith(parts[0], f, io);
      if (off < 0) off = value.length + off;
      off = off.clamp(0, value.length);
      var end = value.length;
      if (parts.length > 1) {
        final len = await _arith(parts[1], f, io);
        end = len < 0 ? value.length + len : off + len;
      }
      return end <= off ? '' : value.substring(off, end.clamp(off, value.length));
    }
    switch (op) {
      case '^^':
        return value.toUpperCase();
      case ',,':
        return value.toLowerCase();
      case '^':
        return value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);
      case ',':
        return value.isEmpty ? value : value[0].toLowerCase() + value.substring(1);
    }
    throw _ExpansionError('\${$expr}: bad substitution');
  }

  Future<String> _replace(String value, String op, Frame f, Io io) async {
    var spec = op.substring(1);
    var all = false;
    var anchor = '';
    if (spec.startsWith('/')) {
      all = true;
      spec = spec.substring(1);
    } else if (spec.startsWith('#') || spec.startsWith('%')) {
      anchor = spec[0];
      spec = spec.substring(1);
    }
    var slash = -1;
    for (var i = 0; i < spec.length; i++) {
      if (spec[i] == r'\') {
        i++;
      } else if (spec[i] == '/') {
        slash = i;
        break;
      }
    }
    final pat = await _expandPattern(Lexer.parseOperand(slash < 0 ? spec : spec.substring(0, slash)), f, io);
    final rep = slash < 0 ? '' : await _expandString(Lexer.parseOperand(spec.substring(slash + 1)), f, io);
    if (pat.isEmpty) return value;
    final re = globRegExp(pat);
    final b = StringBuffer();
    var i = 0;
    var replaced = false;
    while (i <= value.length) {
      var matchEnd = -1;
      if (!(replaced && !all) && (anchor != '#' || i == 0)) {
        for (var j = value.length; j >= i; j--) {
          if (anchor == '%' && j != value.length) break;
          if (j > i && re.hasMatch(value.substring(i, j))) {
            matchEnd = j;
            break;
          }
        }
      }
      if (matchEnd > i) {
        b.write(rep);
        i = matchEnd;
        replaced = true;
        continue;
      }
      if (i < value.length) b.write(value[i]);
      i++;
    }
    return b.toString();
  }

  Future<String> _commandSub(String src, Frame f, Io io) async {
    final Node node;
    try {
      node = Parser.parse(src);
    } on ShellSyntaxError catch (e) {
      io.err.writeln('sh: ${e.message}');
      _subStatus = 2;
      return '';
    }
    final buf = StringBuffer();
    final s = await _subshell(node, f, Io(ShellInput(''), buf, io.err));
    _subStatus = s;
    _status = s;
    return buf.toString().replaceFirst(RegExp(r'\n+$'), '');
  }

  Future<int> _arith(String expr, Frame f, Io io) async {
    final text = await _expandString(Lexer.parseHereDoc(expr), f, io);
    try {
      return Arith(
        read: (n) => int.tryParse((f.vars[n] ?? '').trim()) ?? 0,
        write: (n, v) => f.vars[n] = '$v',
      ).eval(text);
    } on FormatException catch (e) {
      throw _ExpansionError('${expr.trim()}: ${e.message}');
    }
  }
}
