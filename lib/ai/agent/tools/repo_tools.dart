import '../../../github/github_client.dart';
import '../../../github/models.dart';
import '../changeset.dart';
import '../tool.dart';

/// Read/write view of a repository at a branch, through a [Changeset].
class RepoContext {
  RepoContext({
    required this.github,
    required this.repo,
    required this.branch,
    required this.changeset,
    this._tree,
  });

  final GitHubClient github;
  final RepoRef repo;
  final String branch;
  final Changeset changeset;

  RepoTree? _tree;
  final Map<String, String> _cache = {};

  Future<RepoTree> tree() async => _tree ??= await github.tree(repo, branch);

  /// All file paths, including staged additions and minus staged deletions.
  Future<List<String>> paths() async {
    final t = await tree();
    final deleted = changeset.deletedPaths.toSet();
    return {
      ...t.files.map((f) => f.path).where((p) => !deleted.contains(p)),
      ...changeset.addedPaths,
    }.toList()..sort();
  }

  /// Content at the base commit (cached); null when the file doesn't exist.
  Future<String?> original(String path) async {
    if (_cache.containsKey(path)) return _cache[path];
    final t = await tree();
    if (!t.files.any((f) => f.path == path)) return null;
    final text = await github.file(repo, path, ref: t.commitSha);
    return _cache[path] = text;
  }

  /// Current content including staged edits; null when absent.
  Future<String?> read(String path) async {
    final staged = changeset.read(path);
    if (staged.found) return staged.content;
    return original(path);
  }

  Future<void> write(String path, String content) async =>
      changeset.write(path, content, original: await original(path));

  Future<void> delete(String path) async =>
      changeset.delete(path, original: await original(path));
}

String _norm(String path) {
  var p = path.trim();
  while (p.startsWith('./') || p.startsWith('/')) {
    p = p.startsWith('./') ? p.substring(2) : p.substring(1);
  }
  return p;
}

/// Simple glob: `*` (no slash), `**` (any), `?`.
RegExp globToRegex(String glob) {
  final b = StringBuffer('^');
  for (var i = 0; i < glob.length; i++) {
    final c = glob[i];
    if (c == '*') {
      if (i + 1 < glob.length && glob[i + 1] == '*') {
        b.write('.*');
        i++;
        if (i + 1 < glob.length && glob[i + 1] == '/') i++;
      } else {
        b.write('[^/]*');
      }
    } else if (c == '?') {
      b.write('[^/]');
    } else {
      b.write(RegExp.escape(c));
    }
  }
  b.write(r'$');
  return RegExp(b.toString());
}

const _binaryExt = {
  'png', 'jpg', 'jpeg', 'gif', 'webp', 'ico', 'pdf', 'zip', 'gz', 'jar',
  'ttf', 'otf', 'woff', 'woff2', 'mp4', 'mp3', 'wav', 'so', 'dylib', 'a',
  'class', 'lock', 'keystore', 'jks', 'bin', 'exe',
};

bool _looksBinary(String path) =>
    _binaryExt.contains(path.split('.').last.toLowerCase());

List<AgentTool> repoTools(RepoContext ctx) => [
  _ListFiles(ctx),
  _ReadFile(ctx),
  _SearchCode(ctx),
  _WriteFile(ctx),
  _EditFile(ctx),
  _DeleteFile(ctx),
  _ViewChanges(ctx),
];

class _ListFiles extends AgentTool {
  _ListFiles(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'list_files';
  @override
  String get description =>
      'List repository file paths. Optionally filter with a glob such as '
      '"lib/**/*.dart" or "*.md". Returns up to 400 paths.';
  @override
  Map<String, Object?> get parameters => schema({
    'glob': str('Optional glob filter. Omit to list everything.'),
  });
  @override
  String label(Map<String, Object?> input) => 'List ${input.opt('glob') ?? 'files'}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final glob = input.opt('glob');
    var paths = await ctx.paths();
    if (glob != null) {
      final re = globToRegex(_norm(glob));
      paths = paths.where((p) => re.hasMatch(p) || re.hasMatch(p.split('/').last)).toList();
    }
    if (paths.isEmpty) return const ToolOutput('No files match.');
    final shown = paths.take(400).join('\n');
    final more = paths.length > 400 ? '\n… and ${paths.length - 400} more' : '';
    return ToolOutput('${paths.length} files\n$shown$more');
  }
}

class _ReadFile extends AgentTool {
  _ReadFile(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'read_file';
  @override
  String get description =>
      'Read a file (including any edits you have staged). Lines are numbered. '
      'For large files pass start_line/end_line.';
  @override
  Map<String, Object?> get parameters => schema({
    'path': str('Repository-relative path.'),
    'start_line': integer('First line to return (1-based).'),
    'end_line': integer('Last line to return (inclusive).'),
  }, required: ['path']);
  @override
  String label(Map<String, Object?> input) => 'Read ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final path = _norm(input.need('path'));
    if (_looksBinary(path)) return ToolOutput.error('$path looks like a binary file.');
    final text = await ctx.read(path);
    if (text == null) return ToolOutput.error('File not found: $path');
    final lines = text.split('\n');
    final start = (input.optInt('start_line') ?? 1).clamp(1, lines.length);
    final end = (input.optInt('end_line') ?? (start + 799)).clamp(start, lines.length);
    final out = StringBuffer();
    for (var i = start; i <= end; i++) {
      out.writeln('${i.toString().padLeft(5)}  ${lines[i - 1]}');
    }
    if (end < lines.length) {
      out.writeln('… ${lines.length - end} more lines (use start_line=${end + 1}).');
    }
    return ToolOutput(out.toString());
  }
}

class _SearchCode extends AgentTool {
  _SearchCode(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'search_code';
  @override
  String get description =>
      'Search file contents for a regular expression. Scans files matching '
      '`glob` (default: common source files, up to 120 files). Returns '
      'matching lines with paths and line numbers.';
  @override
  Map<String, Object?> get parameters => schema({
    'pattern': str('Regular expression (case-insensitive).'),
    'glob': str('Limit the search to paths matching this glob, e.g. "lib/**".'),
  }, required: ['pattern']);
  @override
  String label(Map<String, Object?> input) => 'Search “${input['pattern']}”';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final RegExp pattern;
    try {
      pattern = RegExp(input.need('pattern'), caseSensitive: false);
    } on FormatException catch (e) {
      return ToolOutput.error('Invalid regex: ${e.message}');
    }
    final glob = input.opt('glob');
    final tree = await ctx.tree();
    final sizes = {for (final f in tree.files) f.path: f.size};
    var candidates = (await ctx.paths()).where((p) => !_looksBinary(p));
    if (glob != null) {
      final re = globToRegex(_norm(glob));
      candidates = candidates.where((p) => re.hasMatch(p));
    } else {
      candidates = candidates.where(
        (p) => !p.contains('node_modules/') && !p.startsWith('build/') && !p.contains('/generated/'),
      );
    }
    final files = candidates.where((p) => (sizes[p] ?? 0) < 250000).take(120).toList();

    final hits = <String>[];
    final contents = await Future.wait(files.map((p) async {
      try {
        return (p, await ctx.read(p));
      } catch (_) {
        return (p, null);
      }
    }));
    for (final (path, text) in contents) {
      if (text == null) continue;
      final lines = text.split('\n');
      for (var i = 0; i < lines.length && hits.length < 150; i++) {
        if (pattern.hasMatch(lines[i])) {
          final line = lines[i].trim();
          hits.add('$path:${i + 1}: ${line.length > 200 ? '${line.substring(0, 200)}…' : line}');
        }
      }
    }
    if (hits.isEmpty) {
      return ToolOutput('No matches in ${files.length} files.');
    }
    return ToolOutput('${hits.length} matches (scanned ${files.length} files)\n${hits.join('\n')}');
  }
}

class _WriteFile extends AgentTool {
  _WriteFile(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'write_file';
  @override
  String get description =>
      'Create or overwrite a file with complete new content. Staged for the '
      "user's review; prefer edit_file for small changes to existing files.";
  @override
  Map<String, Object?> get parameters => schema({
    'path': str('Repository-relative path.'),
    'content': str('The full file content.'),
  }, required: ['path', 'content']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  String label(Map<String, Object?> input) => 'Write ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final path = _norm(input.need('path'));
    final content = input['content'];
    if (content is! String) return const ToolOutput.error('content must be a string.');
    await ctx.write(path, content);
    return ToolOutput('Staged $path (${content.split('\n').length} lines).');
  }
}

class _EditFile extends AgentTool {
  _EditFile(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'edit_file';
  @override
  String get description =>
      'Replace an exact snippet in a file. `old_text` must match exactly once '
      '(include surrounding lines to make it unique). Set replace_all to '
      'change every occurrence.';
  @override
  Map<String, Object?> get parameters => schema({
    'path': str('Repository-relative path.'),
    'old_text': str('Exact text to replace, including whitespace.'),
    'new_text': str('Replacement text.'),
    'replace_all': {'type': 'boolean', 'description': 'Replace every occurrence.'},
  }, required: ['path', 'old_text', 'new_text']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  String label(Map<String, Object?> input) => 'Edit ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final path = _norm(input.need('path'));
    final oldText = input['old_text'];
    final newText = input['new_text'];
    if (oldText is! String || oldText.isEmpty || newText is! String) {
      return const ToolOutput.error('old_text and new_text must be strings; old_text non-empty.');
    }
    final text = await ctx.read(path);
    if (text == null) return ToolOutput.error('File not found: $path');
    final count = oldText.allMatches(text).length;
    if (count == 0) {
      return ToolOutput.error('old_text not found in $path. Re-read the file and copy the text exactly.');
    }
    final all = input['replace_all'] == true;
    if (count > 1 && !all) {
      return ToolOutput.error('old_text matches $count times in $path. Add context to make it unique, or set replace_all.');
    }
    final updated = all ? text.replaceAll(oldText, newText) : text.replaceFirst(oldText, newText);
    await ctx.write(path, updated);
    return ToolOutput('Edited $path (${all ? count : 1} replacement${count > 1 && all ? 's' : ''}).');
  }
}

class _DeleteFile extends AgentTool {
  _DeleteFile(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'delete_file';
  @override
  String get description => 'Stage deletion of a file.';
  @override
  Map<String, Object?> get parameters => schema({'path': str('Repository-relative path.')}, required: ['path']);
  @override
  ToolRisk get risk => ToolRisk.stage;
  @override
  String label(Map<String, Object?> input) => 'Delete ${input['path']}';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final path = _norm(input.need('path'));
    if (await ctx.read(path) == null) return ToolOutput.error('File not found: $path');
    await ctx.delete(path);
    return ToolOutput('Staged deletion of $path.');
  }
}

class _ViewChanges extends AgentTool {
  _ViewChanges(this.ctx);
  final RepoContext ctx;

  @override
  String get name => 'view_changes';
  @override
  String get description => 'Show a unified diff of everything staged so far.';
  @override
  Map<String, Object?> get parameters => schema({});
  @override
  String label(Map<String, Object?> input) => 'Review staged changes';

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final changes = ctx.changeset.changes;
    if (changes.isEmpty) return const ToolOutput('No staged changes.');
    final out = StringBuffer();
    for (final c in changes) {
      if (c.isDeleted) {
        out.writeln('deleted: ${c.path}');
      } else {
        out.write(c.diff.unified(path: c.path));
      }
    }
    return ToolOutput(out.toString());
  }
}
