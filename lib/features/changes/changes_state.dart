import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/agent/changeset.dart';
import '../../ai/agent/tools/repo_tools.dart';
import '../../core/storage/prefs.dart';
import '../../env/env_state.dart';
import '../../sandbox/vfs.dart';
import '../../sandbox/workspace_env.dart';
import '../../github/github_state.dart';

String? _storageKey(Workspace? ws) =>
    ws == null ? null : 'changes.${ws.ref.fullName}@${ws.branch}';

/// The staged changes for the active workspace, shared by the agent and the
/// editor. One instance per workspace; survives restarts.
final changesetProvider = Provider<Changeset>((ref) {
  final key = _storageKey(ref.watch(workspaceProvider));
  return key == null ? Changeset() : Changeset.fromJson(ref.read(prefsProvider).json(key));
});

/// Change notifications for [changesetProvider]. Watch this to rebuild when
/// staged files change; mutate through the notifier so edits persist.
class ChangesController extends Notifier<int> {
  Changeset get changeset => ref.read(changesetProvider);

  @override
  int build() {
    ref.watch(changesetProvider);
    return 0;
  }

  WorkspaceEnvironment? get _local => ref.read(localWorkspaceProvider).env;

  /// Call after mutating [changeset] to persist and notify listeners. When a
  /// local checkout exists, staged edits are mirrored into its files.
  void touch() {
    _persist();
    final env = _local;
    if (env != null) env.apply(changeset.toCommit());
  }

  void _persist() {
    final key = _storageKey(ref.read(workspaceProvider));
    if (key != null) ref.read(prefsProvider).setJson(key, changeset.toJson());
    state++;
  }

  /// Pulls the local checkout's changes (from the agent, the sandbox shell or
  /// a remote run) into the staged set, so Ship shows exactly what's on disk.
  Future<void> syncFromWorkspace() async {
    final env = _local;
    if (env == null) return;
    final status = await env.status();
    final changed = <String>{};
    for (final f in status) {
      if (f.binary) continue;
      changed.add(f.path);
      changeset.write(f.path, f.after, original: f.before);
    }
    for (final c in changeset.changes) {
      if (!changed.contains(c.path)) changeset.revert(c.path);
    }
    _persist();
  }

  Future<void> revert(String path) async {
    changeset.revert(path);
    await _local?.restore(path);
    _persist();
  }

  /// Drops every staged change, restoring local files too.
  Future<void> clear() async {
    final env = _local;
    if (env != null) {
      for (final c in changeset.changes) {
        await env.restore(c.path);
      }
    }
    changeset.clear();
    _persist();
  }

  /// After a commit: the shipped content becomes the new baseline.
  Future<void> markShipped() async {
    final env = _local;
    if (env != null) {
      for (final c in changeset.changes) {
        if (c.after == null) {
          await env.base.delete(c.path);
        } else {
          await env.base.writeText(VfsPath.normalize(c.path), c.after!);
        }
      }
    }
    changeset.clear();
    _persist();
  }
}

final changesProvider = NotifierProvider<ChangesController, int>(ChangesController.new);

/// Number of staged files, for badges.
final stagedCountProvider = Provider<int>((ref) {
  ref.watch(changesProvider);
  return ref.read(changesetProvider).length;
});

/// Repository view for the active workspace through the shared changeset.
/// Null when GitHub or a repo isn't set up. Caches the tree and file reads.
final repoContextProvider = Provider<RepoContext?>((ref) {
  final gh = ref.watch(githubProvider);
  final ws = ref.watch(workspaceProvider);
  final changeset = ref.watch(changesetProvider);
  if (gh == null || ws == null) return null;
  return RepoContext(github: gh, repo: ws.ref, branch: ws.branch, changeset: changeset);
});
