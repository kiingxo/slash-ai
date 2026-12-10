import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:re_editor/re_editor.dart';

import '../../ai/agent/tools/repo_tools.dart';
import '../../core/util/format.dart';
import '../../github/github_state.dart';
import '../changes/changes_state.dart';
import 'code_logic.dart';

enum DocState { loading, ready, binary, tooLarge, deleted, missing, error }

/// One open file: its editing buffer plus what it is compared against.
class OpenDoc {
  OpenDoc(this.path) : language = languageForPath(path);

  final String path;
  final String language;
  DocState state = DocState.loading;
  Object? error;
  int? size;

  /// Content at the base commit; null for files that only exist staged.
  String? original;

  /// Normalised buffer text at the last load or stage: dirty = differs.
  String baseline = '';
  bool dirty = false;

  CodeLineEditingController? controller;
  CodeFindController? find;

  String get text => controller?.text ?? baseline;
  bool get editable => state == DocState.ready && controller != null;

  void dispose() {
    find?.dispose();
    controller?.dispose();
  }
}

/// The editor's open files for one workspace.
///
/// "Stage" writes the buffer into the shared changeset; nothing is pushed
/// from here. Buffers that aren't dirty follow staged changes made elsewhere
/// (e.g. by the agent).
class CodeSession extends ChangeNotifier {
  CodeSession({required this.context, required this.onStaged});

  /// Current repository view (re-read each time so refreshes are picked up).
  final RepoContext? Function() context;

  /// Called after the changeset was mutated.
  final VoidCallback onStaged;

  final List<OpenDoc> docs = [];
  int _active = -1;
  bool _disposed = false;

  OpenDoc? get active => _active >= 0 && _active < docs.length ? docs[_active] : null;
  int get activeIndex => _active;
  bool get hasDirty => docs.any((d) => d.dirty);

  OpenDoc? doc(String path) {
    for (final d in docs) {
      if (d.path == path) return d;
    }
    return null;
  }

  void activate(String path) {
    final i = docs.indexWhere((d) => d.path == path);
    if (i >= 0 && i != _active) {
      _active = i;
      notifyListeners();
    }
  }

  /// Opens [path] (or focuses it when already open).
  Future<void> open(String path) async {
    if (doc(path) != null) return activate(path);
    final d = OpenDoc(path);
    docs.add(d);
    _active = docs.length - 1;
    notifyListeners();
    await _load(d);
  }

  Future<void> reload(OpenDoc d) async {
    d.state = DocState.loading;
    _notify();
    await _load(d);
  }

  Future<void> _load(OpenDoc d) async {
    final ctx = context();
    if (ctx == null) return;
    try {
      if (isBinaryPath(d.path)) {
        d.state = DocState.binary;
        return;
      }
      final tree = await ctx.tree();
      for (final e in tree.files) {
        if (e.path == d.path) {
          d.size = e.size;
          break;
        }
      }
      final staged = ctx.changeset.read(d.path);
      if (staged.found && staged.content == null) {
        d.original = await ctx.original(d.path);
        d.state = DocState.deleted;
        return;
      }
      if (!staged.found && (d.size ?? 0) > kMaxEditableBytes) {
        d.state = DocState.tooLarge;
        return;
      }
      d.original = await ctx.original(d.path);
      final content = staged.found ? staged.content : d.original;
      if (content == null) {
        d.state = DocState.missing;
        return;
      }
      d.size ??= content.length;
      if (content.length > kMaxEditableBytes) {
        d.state = DocState.tooLarge;
        return;
      }
      if (looksBinaryContent(content)) {
        d.state = DocState.binary;
        return;
      }
      _setBuffer(d, content);
      d.state = DocState.ready;
    } catch (e) {
      d.error = e;
      d.state = DocState.error;
    } finally {
      _notify();
    }
  }

  void _setBuffer(OpenDoc d, String content) {
    final old = d.controller;
    final oldFind = d.find;
    final controller = CodeLineEditingController.fromText(
      content,
      CodeLineOptions(
        indentSize: detectIndent(content),
        lineBreak: content.contains('\r\n') ? TextLineBreak.crlf : TextLineBreak.lf,
      ),
    );
    d.controller = controller;
    d.find = CodeFindController(controller);
    d.baseline = controller.text;
    d.dirty = false;
    controller.addListener(() => _onEdit(d));
    if (old != null) {
      // The old editor widget may still reference these until the next frame.
      SchedulerBinding.instance.addPostFrameCallback((_) {
        oldFind?.dispose();
        old.dispose();
      });
    }
  }

  void _onEdit(OpenDoc d) {
    final dirty = d.controller!.text != d.baseline;
    if (dirty != d.dirty) {
      d.dirty = dirty;
      _notify();
    }
  }

  /// Stages the buffer of [d] into the shared changeset.
  Future<void> stage(OpenDoc d) async {
    final ctx = context();
    if (ctx == null || !d.editable) return;
    final text = d.controller!.text;
    if (text == d.original) {
      ctx.changeset.revert(d.path);
    } else {
      await ctx.write(d.path, text);
    }
    d.baseline = text;
    d.dirty = false;
    onStaged();
    _notify();
  }

  /// Throws away unstaged edits in the buffer.
  void discardEdits(OpenDoc d) {
    if (!d.editable) return;
    d.controller!.text = d.baseline;
    d.controller!.clearHistory();
    d.dirty = false;
    _notify();
  }

  /// Creates a new empty file, staged, and opens it.
  Future<void> create(String path, {String content = ''}) async {
    final ctx = context();
    if (ctx == null) return;
    await ctx.write(path, content);
    onStaged();
    await open(path);
  }

  /// Stages deletion of [path] and closes it.
  Future<void> delete(String path) async {
    final ctx = context();
    if (ctx == null) return;
    final original = await ctx.original(path);
    if (original == null) {
      ctx.changeset.revert(path);
    } else {
      await ctx.delete(path);
    }
    onStaged();
    close(path);
  }

  /// Reverts staged changes to [path] and reloads it if open.
  Future<void> revert(String path) async {
    context()?.changeset.revert(path);
    onStaged();
    final d = doc(path);
    if (d != null) {
      if (d.original == null && d.state != DocState.loading) {
        close(path);
      } else {
        await reload(d);
      }
    }
  }

  void close(String path) {
    final i = docs.indexWhere((d) => d.path == path);
    if (i < 0) return;
    final d = docs.removeAt(i);
    if (_active >= docs.length || i < _active) _active--;
    if (_active < 0 && docs.isNotEmpty) _active = 0;
    SchedulerBinding.instance.addPostFrameCallback((_) => d.dispose());
    _notify();
  }

  /// Follows changeset edits made elsewhere for buffers without local edits.
  Future<void> syncWithChangeset() async {
    final ctx = context();
    if (ctx == null) return;
    for (final d in [...docs]) {
      if (d.dirty || d.state == DocState.loading) continue;
      final staged = ctx.changeset.read(d.path);
      if (staged.found && staged.content == null) {
        if (d.state != DocState.deleted) {
          d.state = DocState.deleted;
          _notify();
        }
        continue;
      }
      final content = staged.found ? staged.content : await ctx.original(d.path);
      if (_disposed) return;
      if (content == null) {
        close(d.path);
        continue;
      }
      if (d.state == DocState.deleted) {
        await reload(d);
      } else if (d.editable && content != d.baseline && content != d.controller!.text) {
        d.controller!.text = content;
        d.controller!.clearHistory();
        d.baseline = d.controller!.text;
        d.dirty = false;
        _notify();
      }
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final d in docs) {
      d.dispose();
    }
    super.dispose();
  }
}

/// Recently opened files for the active workspace (in memory, newest first).
class RecentFiles extends Notifier<List<String>> {
  @override
  List<String> build() {
    ref.watch(workspaceProvider);
    return const [];
  }

  void add(String path) => state = [path, ...state.where((p) => p != path)].take(12).toList();

  void remove(String path) => state = state.where((p) => p != path).toList();
}

final recentFilesProvider = NotifierProvider<RecentFiles, List<String>>(RecentFiles.new);

/// Base tree for the active workspace (cached by [RepoContext]).
final codeTreeProvider = FutureProvider((ref) async {
  final ctx = ref.watch(repoContextProvider);
  return ctx?.tree();
});

/// Every path shown in the explorer: base tree plus staged additions.
/// Staged deletions stay listed (struck through) so they can be restored.
List<String> explorerPaths(Iterable<String> treeFiles, Iterable<String> added) =>
    {...treeFiles, ...added}.toList();
