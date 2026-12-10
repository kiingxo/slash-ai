import 'dart:convert';

import '../ops/models.dart';
import '../ops/ops_state.dart';
import '../ops/parsers.dart' show shellQuote;
import '../ops/slashd/slashd_client.dart';
import '../ops/slashd/slashd_state.dart';
import 'command_policy.dart';
import 'environment.dart';

const _cwdMarker = '__SLASH_CWD__';

/// A server the agent operates over SSH: real files, real shell.
///
/// Commands run in a persistent working directory. File writes keep a copy
/// of the previous version under `~/.slash/backups/` on the server and in
/// the [journal], so every change can be undone from the phone. When plain
/// access is denied, reads and writes retry with passwordless `sudo -n`.
class ServerEnvironment extends AgentEnvironment {
  ServerEnvironment({
    required this.server,
    required SshPool pool,
    required this.policy,
    required this.journal,
    this.slashd,
    this.onExec,
  }) : _pool = pool; // ignore: prefer_initializing_formals

  /// Called after every command, for the audit log.
  final void Function(String command, ExecResult result)? onExec;

  /// Connects to the server's slashd, when installed. Native file ops,
  /// search and history go through it; the shell path is the fallback.
  final Future<SlashdHandle?> Function()? slashd;

  /// sha256 of each file as the agent last read it, for conflict checks.
  final Map<String, String> _seen = {};

  Future<SlashdClient?> _d() async {
    try {
      final h = await slashd?.call();
      return h == null || h.client.isClosed ? null : h.client;
    } on Object {
      return null;
    }
  }

  final ServerProfile server;
  final SshPool _pool;

  @override
  final ExecPolicy policy;
  @override
  final ChangeJournal journal;

  String? _cwd;
  String? _home;

  @override
  String get id => 'server:${server.id}';
  @override
  String get name => server.name;
  @override
  EnvKind get kind => EnvKind.server;
  @override
  String get cwd => _cwd ?? '~';
  @override
  String get describe => 'the server ${server.name} (${server.endpoint}) over SSH';

  Future<void> _init() async {
    if (_home != null) return;
    final conn = await _pool.connect(server.id);
    final r = await conn.runRaw(r'printf %s "$HOME"', timeout: const Duration(seconds: 20));
    _home = r.stdoutText.trim().isEmpty ? '/' : r.stdoutText.trim();
    _cwd ??= _home;
  }

  @override
  String resolve(String path) {
    final p = path.trim();
    if (p.startsWith('/')) return _normalize(p);
    if (p == '~' || p.startsWith('~/')) return _normalize('${_home ?? '~'}${p.substring(1)}');
    return _normalize('${_cwd ?? _home ?? '~'}/$p');
  }

  static String _normalize(String abs) {
    final parts = <String>[];
    for (final seg in abs.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return '/${parts.join('/')}';
  }

  bool _denied(String stderr) => stderr.contains('Permission denied') || stderr.contains('Operation not permitted');

  @override
  Future<String?> read(String path) async {
    await _init();
    final abs = resolve(path);
    final d = await _d();
    if (d != null) {
      try {
        final st = await d.callMap('fs.stat', {'path': abs});
        if (st['exists'] != true) return null;
        if (st['kind'] == 'dir') throw EnvException('$abs is a directory. List it with a shell command instead.');
        final r = await d.callMap('fs.read', {'path': abs, 'max_bytes': 600000});
        final content = r['content'];
        if (content is! String) throw EnvException('$abs is a binary file (${r['size']} bytes).');
        if (r['sha256'] is String) _seen[abs] = r['sha256']! as String;
        return content;
      } on SlashdError catch (e) {
        if (!e.isPermissionDenied) throw EnvException(e.message);
      }
    }
    final conn = await _pool.connect(server.id);
    final q = shellQuote(abs);
    final probe = 'if [ -d $q ]; then echo DIR; elif [ -e $q ]; then echo FILE; else echo NONE; fi';
    final kind = (await conn.runRaw(probe, timeout: const Duration(seconds: 20))).stdoutText.trim();
    if (kind == 'NONE') return null;
    if (kind == 'DIR') throw EnvException('$abs is a directory. List it with a shell command instead.');
    var r = await conn.runRaw('head -c 600000 -- $q', timeout: const Duration(seconds: 60));
    if (r.exitCode != 0 && _denied(r.stderrText)) {
      r = await conn.runRaw('sudo -n head -c 600000 -- $q', timeout: const Duration(seconds: 60));
    }
    if (r.exitCode != 0) throw EnvException('Could not read $abs: ${r.stderrText.trim()}');
    return utf8.decode(r.stdout, allowMalformed: true);
  }

  String _stamp() {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }

  /// Writes via stdin so content never touches the command line. Keeps a
  /// backup of the existing file. Returns the backup path, if any.
  Future<String?> _put(String abs, String content, {required bool backup}) async {
    final conn = await _pool.connect(server.id);
    final q = shellQuote(abs);
    final dir = shellQuote(abs.substring(0, abs.lastIndexOf('/')).isEmpty ? '/' : abs.substring(0, abs.lastIndexOf('/')));
    final bak = '${_home ?? '/tmp'}/.slash/backups/${_stamp()}$abs';
    final bq = shellQuote(bak);
    String script(String sudo) => [
      'set -e',
      if (backup) 'if [ -f $q ]; then mkdir -p "\$(dirname $bq)" && $sudo cp -p $q $bq; fi',
      '$sudo mkdir -p $dir',
      if (sudo.isEmpty) 'cat > $q' else '$sudo tee $q > /dev/null',
    ].join('\n');
    var r = await conn.runRaw('sh -c ${shellQuote(script(''))}', stdin: utf8.encode(content), timeout: const Duration(minutes: 2));
    if (r.exitCode != 0 && _denied(r.stderrText)) {
      r = await conn.runRaw('sh -c ${shellQuote(script('sudo -n'))}', stdin: utf8.encode(content), timeout: const Duration(minutes: 2));
    }
    if (r.exitCode != 0) {
      final err = r.stderrText.trim();
      throw EnvException(
        'Could not write $abs: $err${err.contains('sudo') ? ' (passwordless sudo is not set up for ${server.username})' : ''}',
      );
    }
    return backup ? bak : null;
  }

  @override
  Future<void> write(String path, String content) async {
    await _init();
    final abs = resolve(path);
    final d = await _d();
    if (d != null) {
      final expect = _seen[abs];
      final before = await read(abs);
      if (expect != null && _seen[abs] != expect) {
        throw EnvException('$abs changed on ${server.name} after you read it. Read it again and redo the edit.');
      }
      try {
        final r = await d.callMap('fs.write', {
          'path': abs,
          'content': content,
          'expect_sha256': ?_seen[abs],
          'reason': 'slash agent${activeSession == null ? '' : ' · session $activeSession'}',
        });
        if (r['sha256'] is String) _seen[abs] = r['sha256']! as String;
        journal.record(JournalEntry(
          path: abs,
          before: before,
          after: content,
          at: DateTime.now(),
          backup: r['version_id'] == null ? null : 'slashd:${r['version_id']}',
          sessionId: activeSession,
        ));
        return;
      } on SlashdError catch (e) {
        if (e.isConflict) throw EnvException('$abs changed on ${server.name} after you read it. Read it again and redo the edit.');
        if (!e.isPermissionDenied) throw EnvException(e.message);
      }
    }
    final before = await read(abs);
    final backup = await _put(abs, content, backup: before != null);
    journal.record(JournalEntry(
      path: abs,
      before: before,
      after: content,
      at: DateTime.now(),
      backup: before == null ? null : backup,
      sessionId: activeSession,
    ));
  }

  @override
  Future<bool> delete(String path) async {
    await _init();
    final abs = resolve(path);
    final before = await read(abs);
    if (before == null) return false;
    await _put('${_home ?? '/tmp'}/.slash/backups/${_stamp()}$abs', before, backup: false);
    await rawDelete(abs);
    journal.record(JournalEntry(path: abs, before: before, after: null, at: DateTime.now(), sessionId: activeSession));
    return true;
  }

  @override
  Future<void> rawWrite(String path, String content) async {
    await _init();
    final d = await _d();
    if (d != null) {
      try {
        await d.call('fs.write', {'path': resolve(path), 'content': content, 'reason': 'slash undo'});
        _seen.remove(resolve(path));
        return;
      } on SlashdError catch (e) {
        if (!e.isPermissionDenied) throw EnvException(e.message);
      }
    }
    await _put(resolve(path), content, backup: false);
  }

  /// Fast native search through slashd; null when it isn't available.
  Future<String?> nativeSearch(String pattern, {String? path, String? glob, bool ignoreCase = false, bool filesOnly = false}) async {
    final d = await _d();
    if (d == null) return null;
    await _init();
    final r = await d.callMap('search', {
      'root': resolve(path ?? '.'),
      'pattern': pattern,
      'glob': ?glob,
      'ignore_case': ignoreCase,
      'max_results': 300,
    });
    final matches = (r['matches'] as List? ?? const []).whereType<Map<String, dynamic>>();
    if (matches.isEmpty) return 'No matches (${r['files_scanned'] ?? 0} files in ${r['elapsed_ms'] ?? '?'} ms).';
    if (filesOnly) return {for (final m in matches) '${m['path']}'}.join('\n');
    final out = [for (final m in matches) '${m['path']}:${m['line']}:${m['text']}'].join('\n');
    return r['truncated'] == true ? '$out\n… truncated; narrow the search.' : out;
  }

  @override
  Future<void> rawDelete(String path) async {
    final conn = await _pool.connect(server.id);
    final q = shellQuote(resolve(path));
    var r = await conn.runRaw('rm -f -- $q');
    if (r.exitCode != 0 && _denied(r.stderrText)) r = await conn.runRaw('sudo -n rm -f -- $q');
    if (r.exitCode != 0) throw EnvException('Could not delete ${resolve(path)}: ${r.stderrText.trim()}');
  }

  @override
  Future<ExecResult> exec(String command, {Duration timeout = const Duration(minutes: 2)}) async {
    await _init();
    final conn = await _pool.connect(server.id);
    // Run in the persistent cwd, then report the new cwd after the command.
    final wrapped = [
      'cd ${shellQuote(_cwd ?? _home ?? '/')} 2>/dev/null || cd',
      command,
      '__slash_s=\$?; printf "\\n$_cwdMarker%s" "\$(pwd)"; exit \$__slash_s',
    ].join('\n');
    final q = shellQuote(wrapped);
    final r = await conn.runRaw('if command -v bash >/dev/null 2>&1; then exec bash -c $q; else exec sh -c $q; fi', timeout: timeout);
    var out = r.stdoutText;
    final i = out.lastIndexOf(_cwdMarker);
    if (i >= 0) {
      final next = out.substring(i + _cwdMarker.length).trim();
      if (next.startsWith('/')) _cwd = next;
      out = out.substring(0, i);
      if (out.endsWith('\n')) out = out.substring(0, out.length - 1);
    }
    const cap = 60000;
    final truncated = out.length > cap;
    if (truncated) out = '${out.substring(0, cap ~/ 3)}\n… ${out.length - cap} characters omitted …\n${out.substring(out.length - cap * 2 ~/ 3)}';
    final result = ExecResult(
      exitCode: r.exitCode ?? -1,
      stdout: out,
      stderr: r.stderrText,
      elapsed: r.elapsed,
      truncated: truncated,
      where: server.name,
    );
    onExec?.call(command, result);
    return result;
  }
}
