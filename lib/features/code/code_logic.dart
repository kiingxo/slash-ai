import 'package:flutter/material.dart';

import '../../ai/agent/changeset.dart';
import '../../core/util/fuzzy.dart';

// Pure helpers for the code editor: file classification, tree flattening,
// text ranges and AI-response parsing. No widgets or providers in here so the
// logic stays unit-testable.

/// Files above this size open as a notice instead of in the editor.
const kMaxEditableBytes = 500 * 1024;

const _binaryExtensions = {
  'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'tif', 'tiff', 'ico', 'icns',
  'heic', 'psd', 'pdf', 'zip', 'gz', 'tgz', 'bz2', 'xz', '7z', 'rar', 'tar',
  'jar', 'war', 'apk', 'aab', 'ipa', 'dmg', 'ttf', 'otf', 'woff', 'woff2',
  'eot', 'mp4', 'mov', 'avi', 'webm', 'mkv', 'mp3', 'wav', 'ogg', 'flac',
  'aac', 'm4a', 'so', 'dylib', 'dll', 'a', 'o', 'obj', 'class', 'pyc', 'wasm',
  'exe', 'bin', 'keystore', 'jks', 'p12', 'sqlite', 'db', 'riv',
};

String fileName(String path) => path.split('/').last;

String dirName(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? '' : path.substring(0, i);
}

String extensionOf(String path) {
  final name = fileName(path).toLowerCase();
  final dot = name.lastIndexOf('.');
  return dot <= 0 ? '' : name.substring(dot + 1);
}

/// Whether [path] is a binary format by extension.
bool isBinaryPath(String path) => _binaryExtensions.contains(extensionOf(path));

/// Whether already-fetched text looks binary (NUL bytes near the start).
bool looksBinaryContent(String text) {
  final end = text.length < 8000 ? text.length : 8000;
  for (var i = 0; i < end; i++) {
    if (text.codeUnitAt(i) == 0) return true;
  }
  return false;
}

/// Icon and tint for a file in the explorer and tabs.
class FileVisual {
  const FileVisual(this.icon, [this.color]);

  final IconData icon;

  /// Brand-ish tint; null means "use the muted text colour".
  final Color? color;
}

const folderVisual = FileVisual(Icons.folder_rounded);

FileVisual fileVisual(String path) {
  final name = fileName(path).toLowerCase();
  switch (name) {
    case 'dockerfile' || 'docker-compose.yml' || 'docker-compose.yaml' || 'compose.yaml':
      return const FileVisual(Icons.inventory_2_rounded, Color(0xFF2496ED));
    case 'makefile':
      return const FileVisual(Icons.build_rounded, Color(0xFFA1A1AA));
    case 'license' || 'license.md' || 'license.txt' || 'copying':
      return const FileVisual(Icons.gavel_rounded, Color(0xFFFBBF24));
    case '.gitignore' || '.gitattributes' || '.gitmodules':
      return const FileVisual(Icons.call_split_rounded, Color(0xFFF05033));
    case '.env' || '.env.example' || '.env.local':
      return const FileVisual(Icons.key_rounded, Color(0xFFFBBF24));
  }
  if (name.endsWith('.lock') || name == 'package-lock.json') {
    return const FileVisual(Icons.lock_rounded, Color(0xFF6B6B76));
  }
  return switch (extensionOf(path)) {
    'dart' => const FileVisual(Icons.flutter_dash_rounded, Color(0xFF40C4FF)),
    'js' || 'mjs' || 'cjs' => const FileVisual(Icons.javascript_rounded, Color(0xFFF7DF1E)),
    'jsx' || 'tsx' => const FileVisual(Icons.code_rounded, Color(0xFF61DAFB)),
    'ts' => const FileVisual(Icons.code_rounded, Color(0xFF3B82F6)),
    'py' => const FileVisual(Icons.code_rounded, Color(0xFF4B8BBE)),
    'go' => const FileVisual(Icons.code_rounded, Color(0xFF00ADD8)),
    'rs' => const FileVisual(Icons.code_rounded, Color(0xFFDEA584)),
    'kt' || 'kts' => const FileVisual(Icons.code_rounded, Color(0xFFA97BFF)),
    'java' => const FileVisual(Icons.coffee_rounded, Color(0xFFE76F00)),
    'swift' => const FileVisual(Icons.code_rounded, Color(0xFFF05138)),
    'rb' => const FileVisual(Icons.diamond_rounded, Color(0xFFCC342D)),
    'php' => const FileVisual(Icons.php_rounded, Color(0xFF8892BF)),
    'c' || 'h' || 'cc' || 'cpp' || 'hpp' || 'cs' || 'm' || 'mm' =>
      const FileVisual(Icons.code_rounded, Color(0xFF659AD2)),
    'html' || 'htm' => const FileVisual(Icons.html_rounded, Color(0xFFE34C26)),
    'css' || 'scss' || 'sass' || 'less' => const FileVisual(Icons.css_rounded, Color(0xFF2965F1)),
    'json' => const FileVisual(Icons.data_object_rounded, Color(0xFFFBBF24)),
    'yml' || 'yaml' || 'toml' || 'ini' || 'cfg' || 'conf' || 'properties' || 'gradle' || 'xml' || 'plist' =>
      const FileVisual(Icons.tune_rounded, Color(0xFFA78BFA)),
    'md' || 'markdown' || 'mdx' || 'rst' || 'txt' => const FileVisual(Icons.article_rounded, Color(0xFF60A5FA)),
    'sh' || 'bash' || 'zsh' || 'fish' || 'ps1' => const FileVisual(Icons.terminal_rounded, Color(0xFF34D399)),
    'sql' => const FileVisual(Icons.storage_rounded, Color(0xFFE38C00)),
    'svg' => const FileVisual(Icons.polyline_rounded, Color(0xFFFFB13B)),
    'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' || 'bmp' || 'ico' || 'heic' =>
      const FileVisual(Icons.image_rounded, Color(0xFFC084FC)),
    'ttf' || 'otf' || 'woff' || 'woff2' => const FileVisual(Icons.font_download_rounded),
    'mp4' || 'mov' || 'webm' || 'mp3' || 'wav' || 'ogg' => const FileVisual(Icons.movie_rounded),
    'zip' || 'gz' || 'tgz' || 'tar' || '7z' || 'rar' || 'jar' => const FileVisual(Icons.folder_zip_rounded),
    'pdf' => const FileVisual(Icons.picture_as_pdf_rounded, Color(0xFFF87171)),
    _ => const FileVisual(Icons.insert_drive_file_outlined),
  };
}

// ---------------------------------------------------------------------------
// Staged status

enum StageStatus { modified, added, deleted }

/// path → status for every file in [changes].
Map<String, StageStatus> stageStatuses(Iterable<FileChange> changes) => {
  for (final c in changes)
    c.path: c.isDeleted ? StageStatus.deleted : (c.isNew ? StageStatus.added : StageStatus.modified),
};

/// Directories that contain at least one staged change.
Set<String> dirsWithChanges(Iterable<String> changedPaths) {
  final dirs = <String>{};
  for (final p in changedPaths) {
    dirs.addAll(ancestorDirs(p));
  }
  return dirs;
}

/// `a/b/c.dart` → `['a', 'a/b']`.
List<String> ancestorDirs(String path) {
  final parts = path.split('/');
  return [for (var i = 1; i < parts.length; i++) parts.take(i).join('/')];
}

// ---------------------------------------------------------------------------
// Tree

class TreeRow {
  const TreeRow({required this.path, required this.depth, required this.isDir});

  final String path;
  final int depth;
  final bool isDir;

  String get name => fileName(path);

  @override
  String toString() => '${'  ' * depth}${isDir ? '▸ ' : ''}$name';
}

/// Directory index built once from a flat list of file paths; flattening is
/// proportional to what's expanded, not to the repository size.
class FileTree {
  FileTree(Iterable<String> files) {
    for (final file in files) {
      if (file.isEmpty) continue;
      final parts = file.split('/');
      var parent = '';
      for (var i = 0; i < parts.length - 1; i++) {
        final dir = parent.isEmpty ? parts[i] : '$parent/${parts[i]}';
        if (_dirs.add(dir)) (_childDirs[parent] ??= []).add(dir);
        parent = dir;
      }
      (_childFiles[parent] ??= []).add(file);
      fileCount++;
    }
    int byName(String a, String b) => fileName(a).toLowerCase().compareTo(fileName(b).toLowerCase());
    for (final l in _childDirs.values) {
      l.sort(byName);
    }
    for (final l in _childFiles.values) {
      l.sort(byName);
    }
  }

  final _dirs = <String>{};
  final _childDirs = <String, List<String>>{};
  final _childFiles = <String, List<String>>{};
  int fileCount = 0;

  bool isDir(String path) => _dirs.contains(path);

  /// Immediate children of [dir] ('' = root), directories first.
  List<TreeRow> children(String dir, {int depth = 0}) => [
    for (final d in _childDirs[dir] ?? const <String>[]) TreeRow(path: d, depth: depth, isDir: true),
    for (final f in _childFiles[dir] ?? const <String>[]) TreeRow(path: f, depth: depth, isDir: false),
  ];

  /// Visible rows given the set of [expanded] directories.
  List<TreeRow> flatten(Set<String> expanded, {String root = ''}) {
    final out = <TreeRow>[];
    void walk(String dir, int depth) {
      for (final row in children(dir, depth: depth)) {
        out.add(row);
        if (row.isDir && expanded.contains(row.path)) walk(row.path, depth + 1);
      }
    }

    walk(root, 0);
    return out;
  }
}

/// Cleans a user-typed path: trims and drops leading `./` and `/`.
String normalizeNewPath(String input) {
  var p = input.trim();
  while (p.startsWith('./') || p.startsWith('/')) {
    p = p.substring(p.startsWith('./') ? 2 : 1);
  }
  return p;
}

/// Error for a new file at [path] (already normalised), or null when valid.
String? validateNewPath(String path, FileTree tree, Set<String> files) {
  if (path.isEmpty) return 'Enter a file name';
  if (path.endsWith('/')) return 'Add a file name after the folder';
  if (path.contains('\\')) return 'Use / to separate folders';
  final parts = path.split('/');
  if (parts.any((s) => s.isEmpty || s == '.' || s == '..')) return 'That path isn\'t valid';
  if (files.contains(path)) return 'A file with that name already exists';
  if (tree.isDir(path)) return 'A folder with that name already exists';
  for (final dir in ancestorDirs(path)) {
    if (files.contains(dir)) return '$dir is a file, not a folder';
  }
  return null;
}

// ---------------------------------------------------------------------------
// Quick open

/// A quick-open hit: the path and the matched character indices in it.
typedef PathHit = ({String path, List<int> positions});

/// Fuzzy-ranks [paths] for [query]. Matches inside the file name beat matches
/// spread across directories. An empty query keeps the input order.
List<PathHit> rankPaths(String query, Iterable<String> paths, {int limit = 60}) {
  if (query.trim().isEmpty) {
    return [for (final p in paths.take(limit)) (path: p, positions: const <int>[])];
  }
  final scored = <(PathHit, int)>[];
  for (final path in paths) {
    final name = fileName(path);
    final nameStart = path.length - name.length;
    final byName = fuzzyMatch(query, name);
    final byPath = fuzzyMatch(query, path);
    if (byName == null && byPath == null) continue;
    if (byName != null && (byPath == null || byName.score + 12 >= byPath.score)) {
      scored.add(((path: path, positions: [for (final i in byName.positions) i + nameStart]), byName.score + 12));
    } else {
      scored.add(((path: path, positions: byPath!.positions), byPath.score));
    }
  }
  scored.sort((a, b) {
    final s = b.$2.compareTo(a.$2);
    return s != 0 ? s : a.$1.path.length.compareTo(b.$1.path.length);
  });
  return [for (final s in scored.take(limit)) s.$1];
}

// ---------------------------------------------------------------------------
// Text ranges

/// Character offset of ([line], [column]) in [text] (0-based, '\n' separated).
/// Out-of-range positions are clamped.
int offsetOf(String text, int line, int column) {
  var offset = 0;
  for (var l = 0; l < line; l++) {
    final nl = text.indexOf('\n', offset);
    if (nl < 0) return text.length;
    offset = nl + 1;
  }
  var lineEnd = text.indexOf('\n', offset);
  if (lineEnd < 0) lineEnd = text.length;
  if (lineEnd > offset && text.codeUnitAt(lineEnd - 1) == 0x0D) lineEnd--;
  return (offset + column).clamp(offset, lineEnd);
}

/// A line/column span inside a document.
class LineRange {
  const LineRange(this.startLine, this.startColumn, this.endLine, this.endColumn);

  final int startLine;
  final int startColumn;
  final int endLine;
  final int endColumn;

  bool get isEmpty => startLine == endLine && startColumn == endColumn;

  String slice(String text) => text.substring(
    offsetOf(text, startLine, startColumn),
    offsetOf(text, endLine, endColumn),
  );

  /// [text] with this range replaced by [replacement].
  String replace(String text, String replacement) => text.replaceRange(
    offsetOf(text, startLine, startColumn),
    offsetOf(text, endLine, endColumn),
    replacement,
  );

  /// Human label, 1-based: "line 4" or "lines 4–9".
  String get label => startLine == endLine ? 'line ${startLine + 1}' : 'lines ${startLine + 1}–${endLine + 1}';
}

/// Matches [replacement]'s trailing newline to [original]'s, since models
/// tend to drop or add one around code blocks.
String matchTrailingNewline(String original, String replacement) {
  final wants = original.endsWith('\n');
  final has = replacement.endsWith('\n');
  if (wants && !has) return '$replacement\n';
  if (!wants && has) return replacement.substring(0, replacement.length - 1);
  return replacement;
}

/// Indent width used by [text]: 4 if most indented lines use 4-space steps,
/// otherwise 2.
int detectIndent(String text) {
  var two = 0;
  var four = 0;
  for (final line in text.split('\n').take(400)) {
    var n = 0;
    while (n < line.length && line.codeUnitAt(n) == 0x20) {
      n++;
    }
    if (n == 0 || n == line.length) continue;
    if (n % 4 == 0) {
      four++;
    } else if (n % 2 == 0) {
      two++;
    }
  }
  return four > 0 && two == 0 ? 4 : 2;
}

// ---------------------------------------------------------------------------
// AI responses

/// Extracts the code from a fenced block (``` or ~~~, any length ≥ 3). When
/// several blocks are present the longest wins; an unterminated block runs to
/// the end. Returns null when the response has no fenced block.
String? extractFencedCode(String response) {
  final lines = response.replaceAll('\r\n', '\n').split('\n');
  final blocks = <String>[];
  final open = RegExp(r'^\s{0,3}(`{3,}|~{3,})(.*)$');
  List<String>? current;
  var fence = '';
  for (final line in lines) {
    if (current == null) {
      final m = open.firstMatch(line);
      if (m != null && !(m.group(1)![0] == '`' && m.group(2)!.contains('`'))) {
        fence = m.group(1)!;
        current = [];
      }
      continue;
    }
    final t = line.trim();
    if (t.length >= fence.length && t.startsWith(fence) && t.split('').every((c) => c == fence[0])) {
      blocks.add(current.join('\n'));
      current = null;
    } else {
      current.add(line);
    }
  }
  if (current != null && current.isNotEmpty) blocks.add(current.join('\n'));
  if (blocks.isEmpty) return null;
  return blocks.reduce((a, b) => b.length > a.length ? b : a);
}

enum AiIntent { edit, answer }

/// Quick actions in the Ask AI sheet.
enum AiQuickAction {
  explain('Explain', Icons.lightbulb_outline_rounded, AiIntent.answer,
      'Explain what this code does, step by step, and call out anything surprising.'),
  comments('Add comments', Icons.notes_rounded, AiIntent.edit,
      'Add concise, useful doc comments and inline comments. Do not change behaviour.'),
  refactor('Refactor', Icons.auto_fix_high_rounded, AiIntent.edit,
      'Refactor for readability and maintainability without changing behaviour.'),
  bugs('Find bugs', Icons.bug_report_outlined, AiIntent.answer,
      'Review this code for bugs, edge cases and security issues. List each with a short fix.'),
  tests('Write tests', Icons.science_outlined, AiIntent.answer,
      'Write thorough unit tests for this code using the project\'s usual test framework.');

  const AiQuickAction(this.label, this.icon, this.intent, this.instruction);

  final String label;
  final IconData icon;
  final AiIntent intent;
  final String instruction;
}

final _questionStart = RegExp(
  r'^(explain|why|what|how|where|when|who|which|is|are|does|do|can|could|should|would|describe|summari[sz]e|review|tell)\b',
  caseSensitive: false,
);

/// Free-form instructions are edits unless they read like a question.
AiIntent classifyInstruction(String instruction) {
  final t = instruction.trim();
  if (t.endsWith('?') || _questionStart.hasMatch(t)) return AiIntent.answer;
  return AiIntent.edit;
}

const aiEditSystemPrompt =
    'You are an expert software engineer working inside a code editor. You '
    'rewrite one region of a file according to an instruction. Reply with ONLY '
    'the complete replacement for that region in a single fenced code block: '
    'no explanation, no other text. Keep the surrounding indentation, style and '
    'conventions, and never include code outside the region.';

const aiAnswerSystemPrompt =
    'You are an expert software engineer helping inside a code editor. Answer '
    'concisely in GitHub-flavoured Markdown. Use fenced code blocks for code.';

/// Largest file sent to the model in full; larger files get a window around
/// the selection.
const kMaxAiContextChars = 120000;

/// Builds the user prompt for an AI request on [path].
///
/// [selection] is null when the whole file is the target.
String buildAiPrompt({
  required String path,
  required String language,
  required String fullText,
  required String instruction,
  required AiIntent intent,
  LineRange? selection,
}) {
  final fence = '````';
  final lang = language == 'plaintext' ? '' : language;
  final b = StringBuffer('File: $path\n\n');
  if (selection == null) {
    b
      ..writeln('$fence$lang')
      ..writeln(fullText)
      ..writeln(fence)
      ..writeln()
      ..writeln('Instruction: ${instruction.trim()}')
      ..writeln();
    if (intent == AiIntent.edit) {
      b.writeln('Return the complete updated file in one fenced code block and nothing else.');
    }
    return b.toString();
  }
  final selected = selection.slice(fullText);
  b
    ..writeln(fullText.length <= kMaxAiContextChars ? 'Full file for context:' : 'Excerpt for context:')
    ..writeln('$fence$lang')
    ..writeln(_context(fullText, selection))
    ..writeln(fence)
    ..writeln()
    ..writeln('Selected region (${selection.label}):')
    ..writeln('$fence$lang')
    ..writeln(selected)
    ..writeln(fence)
    ..writeln()
    ..writeln('Instruction: ${instruction.trim()}')
    ..writeln();
  if (intent == AiIntent.edit) {
    b.writeln(
      'Return ONLY the full replacement for the selected region in one fenced '
      'code block. It replaces exactly ${selection.label}; do not repeat code '
      'outside the region.',
    );
  } else {
    b.writeln('Focus on the selected region.');
  }
  return b.toString();
}

String _context(String text, LineRange sel) {
  if (text.length <= kMaxAiContextChars) return text;
  final lines = text.split('\n');
  final from = (sel.startLine - 200).clamp(0, lines.length);
  final to = (sel.endLine + 200).clamp(from, lines.length);
  return lines.sublist(from, to).join('\n');
}

/// Output budget for a reply that must reproduce [chars] characters of code.
int aiMaxTokens(int chars) => (chars ~/ 3 + 2048).clamp(4000, 32000);
