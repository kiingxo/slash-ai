import '../../../env/command_policy.dart';
import '../../../env/environment.dart';
import '../../../env/server_env.dart';
import '../../../ops/parsers.dart' show shellQuote;
import '../tool.dart';

/// Saves a durable note about an environment (its dossier).
typedef RememberFn = Future<void> Function(AgentEnvironment env, String note);

/// File, search and shell tools over one or more environments. The first
/// environment is the default; tools take an optional `target` naming
/// another one.
List<AgentTool> envTools(
  List<AgentEnvironment> envs, {
  required bool allowWrites,
  RememberFn? remember,
}) {
  if (envs.isEmpty) return const [];
  final ctx = _Envs(envs);
  return [
    _ReadFile(ctx),
    _Search(ctx),
    _Shell(ctx, allowWrites: allowWrites),
    if (allowWrites) ...[_EditFile(ctx), _WriteFile(ctx), _Undo(ctx)],
    if (remember != null) _Remember(ctx, remember),
  ];
}

class _Envs {
  _Envs(this.all);

  final List<AgentEnvironment> all;

  Map<String, Object?> get targetParam => str(
    'Where to run: ${all.map((e) => e.name).join(', ')}. Defaults to ${all.first.name}.',
    oneOf: [for (final e in all) e.name],
  );

  AgentEnvironment pick(Map<String, Object?> input) {
    final t = input.opt('target');
    if (t == null) return all.first;
    final q = t.toLowerCase();
    return all.firstWhere(
      (e) => e.name.toLowerCase() == q || e.id == t,
      orElse: () => throw ToolInputError('Unknown target "$t". Use one of: ${all.map((e) => e.name).join(', ')}.'),
    );
  }

  String prefix(AgentEnvironment env) => all.length > 1 ? '${env.name}: ' : '';
}

String _numbered(String text, int offset, int limit) {
  final lines = text.split('\n');
  final start = (offset - 1).clamp(0, lines.length);
  final end = (start + limit).clamp(0, lines.length);
  final width = '$end'.length;
  final b = StringBuffer();
  for (var i = start; i < end; i++) {
    var line = lines[i];
    if (line.length > 2000) line = '${line.substring(0, 2000)}… (line truncated)';
    b.writeln('${'${i + 1}'.padLeft(width)}\t$line');
  }
  if (end < lines.length) b.writeln('… ${lines.length - end} more lines. Read again with offset ${end + 1}.');
  return b.toString();
}

class _ReadFile extends AgentTool {
  _ReadFile(this.ctx);
  final _Envs ctx;

  @override
  String get name => 'read_file';
  @override
  String get description =>
      'Read a text file with line numbers. Relative paths resolve against the working directory. '
      'Large files return 400 lines at a time; pass offset to continue.';
  @override
  Map<String, Object?> get parameters => schema({
    'path': str('File path, absolute or relative to the working directory.'),
    'offset': integer('1-based line to start at.'),
    'limit': integer('Number of lines (default 400).'),
    'target': ctx.targetParam,
  }, required: ['path']);
  @override
  String label(Map<String, Object?> input) => 'read ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    final path = input.need('path');
    final text = await env.read(path);
    if (text == null) return ToolOutput.error('${env.resolve(path)} does not exist on ${env.name}.');
    if (text.isEmpty) return ToolOutput('${env.resolve(path)} is empty.');
    return ToolOutput(_numbered(text, input.optInt('offset') ?? 1, input.optInt('limit') ?? 400));
  }
}

class _Search extends AgentTool {
  _Search(this.ctx);
  final _Envs ctx;

  @override
  String get name => 'search';
  @override
  String get description =>
      'Search file contents with a regular expression (like ripgrep) under a directory. Returns '
      'path:line:text matches. Use glob to restrict files (e.g. "*.ts"), or files_only to list paths.';
  @override
  Map<String, Object?> get parameters => schema({
    'pattern': str('Extended regular expression.'),
    'path': str('Directory or file to search (default: working directory).'),
    'glob': str('Only files matching this name glob, e.g. "*.conf".'),
    'files_only': {'type': 'boolean', 'description': 'Only list matching file paths.'},
    'ignore_case': {'type': 'boolean', 'description': 'Case-insensitive.'},
    'target': ctx.targetParam,
  }, required: ['pattern']);
  @override
  String label(Map<String, Object?> input) => 'search “${input['pattern']}”${input['path'] == null ? '' : ' in ${input['path']}'}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    if (env is ServerEnvironment) {
      final fast = await env.nativeSearch(
        input.need('pattern'),
        path: input.opt('path'),
        glob: input.opt('glob'),
        ignoreCase: input['ignore_case'] == true,
        filesOnly: input['files_only'] == true,
      );
      if (fast != null) return ToolOutput(fast);
    }
    final flags = [
      '-rnIE',
      if (input['ignore_case'] == true) '-i',
      if (input['files_only'] == true) '-l',
      if (input.opt('glob') case final g?) '--include=${shellQuote(g)}',
      for (final d in const ['.git', 'node_modules', '.dart_tool', 'build', 'dist', '.next', 'vendor', '__pycache__', '.venv']) '--exclude-dir=$d',
    ].join(' ');
    final where = shellQuote(input.opt('path') ?? '.');
    final cmd = 'grep $flags -- ${shellQuote(input.need('pattern'))} $where 2>/dev/null | head -n 300';
    final r = await env.exec(cmd, timeout: const Duration(seconds: 90));
    final out = r.stdout.trim();
    if (out.isEmpty) return const ToolOutput('No matches.');
    final n = '\n'.allMatches(out).length + 1;
    return ToolOutput(n >= 300 ? '$out\n… stopped at 300 matches; narrow the search.' : out);
  }
}

class _Shell extends AgentTool {
  _Shell(this.ctx, {required this.allowWrites});
  final _Envs ctx;
  final bool allowWrites;

  @override
  String get name => 'bash';
  @override
  String get description => [
    'Run a shell command and return its output and exit code. The working directory persists between calls (cd works).',
    for (final e in ctx.all) '- ${e.name}: ${e.describe}',
    'Prefer read_file/search/edit_file for files. Avoid interactive programs and never-ending commands '
        '(use `tail -n`, `journalctl -n`, `--no-pager`, `timeout 20 …`). '
        'Commands that change a live system wait for the user\'s approval; say in one line what each is for.',
    if (!allowWrites) 'You are in read-only mode: only run commands that inspect state.',
  ].join('\n');
  @override
  Map<String, Object?> get parameters => schema({
    'command': str('The command line.'),
    'timeout_seconds': integer('Max seconds to wait (default 120, max 900).'),
    'target': ctx.targetParam,
  }, required: ['command']);
  @override
  ToolRisk get risk => ToolRisk.live;

  @override
  ToolRisk riskFor(Map<String, Object?> input) {
    final env = ctx.pick(input);
    final cmd = input.need('command');
    // Read-only sessions never ask: anything that isn't a read is refused.
    if (!allowWrites) return ToolRisk.read;
    return env.needsApproval(cmd) ? ToolRisk.live : ToolRisk.stage;
  }

  @override
  String label(Map<String, Object?> input) => '${ctx.prefix(ctx.pick(input))}\$ ${input['command']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    final command = input.need('command');
    if (!allowWrites && env.kind == EnvKind.server && env.classify(command) != CommandClass.readOnly) {
      return ToolOutput.error(
        'Refused: this is a read-only session and that command could change the server. '
        'Investigate with read-only commands, and put the fix in your answer for the user to approve.',
      );
    }
    final secs = (input.optInt('timeout_seconds') ?? 120).clamp(5, 900);
    final r = await env.exec(command, timeout: Duration(seconds: secs));
    final body = r.combined.isEmpty ? '(no output)' : r.combined;
    return ToolOutput('exit ${r.exitCode} · ${r.where} · cwd ${env.cwd} · ${(r.elapsed.inMilliseconds / 1000).toStringAsFixed(1)}s\n$body',
        isError: false);
  }
}

class _EditFile extends AgentTool {
  _EditFile(this.ctx);
  final _Envs ctx;

  @override
  String get name => 'edit_file';
  @override
  String get description =>
      'Replace exact text in a file. old_text must match the file exactly (whitespace included) and be '
      'unique unless replace_all is true. Read the file first. On servers the previous version is backed '
      'up and every change can be undone.';
  @override
  Map<String, Object?> get parameters => schema({
    'path': str('File to edit.'),
    'old_text': str('Exact text to replace.'),
    'new_text': str('Replacement text.'),
    'replace_all': {'type': 'boolean', 'description': 'Replace every occurrence.'},
    'target': ctx.targetParam,
  }, required: ['path', 'old_text', 'new_text']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  ToolRisk riskFor(Map<String, Object?> input) => _writeRisk(ctx.pick(input));
  @override
  String label(Map<String, Object?> input) => 'edit ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    final path = input.need('path');
    final before = await env.read(path);
    if (before == null) return ToolOutput.error('${env.resolve(path)} does not exist. Use write_file to create it.');
    final newText = input['new_text'];
    if (newText is! String) throw const ToolInputError('Missing required string "new_text".');
    final after = applyEdit(before, input.need('old_text'), newText, all: input['replace_all'] == true, path: env.resolve(path));
    await env.write(path, after);
    return ToolOutput('Edited ${env.resolve(path)} on ${env.name}.\n${_context(after, newText)}');
  }

  static String _context(String content, String inserted) {
    final at = content.indexOf(inserted);
    if (at < 0 || inserted.isEmpty) return '';
    final line = '\n'.allMatches(content.substring(0, at)).length + 1;
    final span = '\n'.allMatches(inserted).length + 1;
    return _numbered(content, (line - 3).clamp(1, 1 << 30), span + 6);
  }
}

ToolRisk _writeRisk(AgentEnvironment env) => env.kind == EnvKind.workspace
    ? ToolRisk.stage
    : (env.policy.needsApproval(CommandClass.mutating) ? ToolRisk.live : ToolRisk.stage);

class _WriteFile extends AgentTool {
  _WriteFile(this.ctx);
  final _Envs ctx;

  @override
  String get name => 'write_file';
  @override
  String get description =>
      'Create a file or replace its whole content. Prefer edit_file for changes to existing files.';
  @override
  Map<String, Object?> get parameters => schema({
    'path': str('File to write.'),
    'content': str('Complete new content.'),
    'target': ctx.targetParam,
  }, required: ['path', 'content']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  ToolRisk riskFor(Map<String, Object?> input) => _writeRisk(ctx.pick(input));
  @override
  String label(Map<String, Object?> input) => 'write ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    final content = input['content'];
    if (content is! String) throw const ToolInputError('Missing required string "content".');
    final path = input.need('path');
    final existed = await env.read(path) != null;
    await env.write(path, content);
    return ToolOutput('${existed ? 'Replaced' : 'Created'} ${env.resolve(path)} on ${env.name} (${'\n'.allMatches(content).length + 1} lines).');
  }
}

class _Undo extends AgentTool {
  _Undo(this.ctx);
  final _Envs ctx;

  @override
  String get name => 'undo_edit';
  @override
  String get description => 'Revert the most recent change you made to a file (restores the previous content).';
  @override
  Map<String, Object?> get parameters => schema({'path': str('File to revert.'), 'target': ctx.targetParam}, required: ['path']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  ToolRisk riskFor(Map<String, Object?> input) => _writeRisk(ctx.pick(input));
  @override
  String label(Map<String, Object?> input) => 'undo ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    final abs = env.resolve(input.need('path'));
    final key = env.kind == EnvKind.workspace ? abs.substring(1) : abs;
    final entry = env.journal.entries.lastWhere(
      (e) => e.path == key,
      orElse: () => throw ToolInputError('No recorded change to $abs.'),
    );
    await env.undo(entry);
    return ToolOutput('Reverted $abs to its previous content.');
  }
}

class _Remember extends AgentTool {
  _Remember(this.ctx, this.save);
  final _Envs ctx;
  final RememberFn save;

  @override
  String get name => 'remember';
  @override
  String get description =>
      'Save a durable fact about an environment to its dossier, so future sessions start knowing it: '
      'what runs there, where configs and logs live, how deploys work, a fix that worked. One concise '
      'line per fact. Never store secrets.';
  @override
  Map<String, Object?> get parameters => schema({'note': str('The fact to remember.'), 'target': ctx.targetParam}, required: ['note']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  String label(Map<String, Object?> input) => 'remember · ${input['note']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final env = ctx.pick(input);
    await save(env, input.need('note'));
    return ToolOutput('Saved to the ${env.name} dossier.');
  }
}
