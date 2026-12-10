import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/agent/changeset.dart';
import '../../ai/agent/tools/repo_tools.dart';
import '../../core/storage/prefs.dart';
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

  /// Call after mutating [changeset] to persist and notify listeners.
  void touch() {
    final key = _storageKey(ref.read(workspaceProvider));
    if (key != null) ref.read(prefsProvider).setJson(key, changeset.toJson());
    state++;
  }

  void revert(String path) {
    changeset.revert(path);
    touch();
  }

  void clear() {
    changeset.clear();
    touch();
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
