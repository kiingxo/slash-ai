import '../../core/util/line_diff.dart';

/// One staged file change.
class FileChange {
  const FileChange({required this.path, required this.before, required this.after});

  final String path;

  /// Content at the base commit; null when the file is new.
  final String? before;

  /// New content; null when the file is deleted.
  final String? after;

  bool get isNew => before == null;
  bool get isDeleted => after == null;

  LineDiff get diff => LineDiff.compute(before ?? '', after ?? '');
}

/// In-memory overlay of edits on top of a repository snapshot.
///
/// Agents and the editor stage changes here; nothing touches GitHub until the
/// user reviews the diff and ships it as a single commit.
class Changeset {
  final Map<String, String?> _staged = {};
  final Map<String, String?> _originals = {};

  bool get isEmpty => changes.isEmpty;
  int get length => changes.length;

  /// Changes that actually differ from the original.
  List<FileChange> get changes => [
    for (final path in (_staged.keys.toList()..sort()))
      if (_staged[path] != _originals[path])
        FileChange(path: path, before: _originals[path], after: _staged[path]),
  ];

  bool isStaged(String path) => _staged.containsKey(path);

  /// The staged content, or `(found: false)` when [path] is untouched.
  ({bool found, String? content}) read(String path) =>
      _staged.containsKey(path) ? (found: true, content: _staged[path]) : (found: false, content: null);

  /// Stages [content] for [path]; [original] is the base content (null = new).
  void write(String path, String? content, {required String? original}) {
    _originals.putIfAbsent(path, () => original);
    _staged[path] = content;
  }

  void delete(String path, {required String? original}) =>
      write(path, null, original: original);

  void revert(String path) {
    _staged.remove(path);
    _originals.remove(path);
  }

  void clear() {
    _staged.clear();
    _originals.clear();
  }

  /// Paths created by staging that don't exist in the base tree.
  Iterable<String> get addedPaths =>
      changes.where((c) => c.isNew && !c.isDeleted).map((c) => c.path);

  Iterable<String> get deletedPaths => changes.where((c) => c.isDeleted).map((c) => c.path);

  /// path → new content (null for deletions), ready for a commit.
  Map<String, String?> toCommit() => {for (final c in changes) c.path: c.after};

  int get additions => changes.fold(0, (n, c) => n + c.diff.additions);
  int get deletions => changes.fold(0, (n, c) => n + c.diff.deletions);

  Map<String, Object?> toJson() => {
    'staged': _staged,
    'originals': _originals,
  };

  static Changeset fromJson(Object? json) {
    final c = Changeset();
    if (json is Map) {
      final staged = json['staged'];
      final originals = json['originals'];
      if (staged is Map) {
        staged.forEach((k, v) => c._staged['$k'] = v as String?);
      }
      if (originals is Map) {
        originals.forEach((k, v) => c._originals['$k'] = v as String?);
      }
    }
    return c;
  }
}
