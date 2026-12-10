import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/storage/prefs.dart';
import '../core/storage/vault.dart';
import 'github_client.dart';
import 'models.dart';

class GitHubSession {
  const GitHubSession({required this.token, required this.user});

  final String token;
  final GhUser user;
}

/// Signed-in GitHub account (null when signed out).
class GitHubSessionController extends AsyncNotifier<GitHubSession?> {
  @override
  Future<GitHubSession?> build() async {
    final token = await ref.read(vaultProvider).read(VaultKeys.githubToken);
    if (token == null) return null;
    final prefs = ref.read(prefsProvider);
    final cached = prefs.json(PrefKeys.githubUser);
    if (cached != null) {
      return GitHubSession(token: token, user: GhUser.fromJson(cached));
    }
    final user = await GitHubClient(token).viewer();
    await prefs.setJson(PrefKeys.githubUser, user.toJson());
    return GitHubSession(token: token, user: user);
  }

  /// Validates and stores a token (from device flow or a pasted PAT).
  Future<GhUser> signIn(String token) async {
    final user = await GitHubClient(token.trim()).viewer();
    await ref.read(vaultProvider).write(VaultKeys.githubToken, token.trim());
    await ref.read(prefsProvider).setJson(PrefKeys.githubUser, user.toJson());
    state = AsyncData(GitHubSession(token: token.trim(), user: user));
    return user;
  }

  Future<void> signOut() async {
    await ref.read(vaultProvider).delete(VaultKeys.githubToken);
    await ref.read(prefsProvider).remove(PrefKeys.githubUser);
    state = const AsyncData(null);
  }
}

final githubSessionProvider =
    AsyncNotifierProvider<GitHubSessionController, GitHubSession?>(GitHubSessionController.new);

final githubProvider = Provider<GitHubClient?>((ref) {
  final session = ref.watch(githubSessionProvider).value;
  return session == null ? null : GitHubClient(session.token);
});

/// Throws a friendly error when a feature needs GitHub and it's not connected.
GitHubClient requireGitHub(Ref ref) {
  final gh = ref.watch(githubProvider);
  if (gh == null) throw StateError('Connect GitHub in Settings to use this.');
  return gh;
}

final reposProvider = FutureProvider<List<Repo>>((ref) async {
  return requireGitHub(ref).repos();
});

/// The repository + branch every module works against.
class Workspace {
  const Workspace({required this.repo, required this.branch});

  final Repo repo;
  final String branch;

  RepoRef get ref => repo.ref;

  Map<String, Object?> toJson() => {'repo': repo.toJson(), 'branch': branch};

  static Workspace? fromJson(Object? json) {
    if (json is! Map) return null;
    try {
      return Workspace(repo: Repo.fromJson(json['repo']), branch: '${json['branch']}');
    } on FormatException {
      return null;
    }
  }
}

class WorkspaceController extends Notifier<Workspace?> {
  @override
  Workspace? build() => Workspace.fromJson(ref.read(prefsProvider).json(PrefKeys.activeRepo));

  Future<void> select(Repo repo, {String? branch}) async {
    final ws = Workspace(repo: repo, branch: branch ?? repo.defaultBranch);
    state = ws;
    final prefs = ref.read(prefsProvider);
    await prefs.setJson(PrefKeys.activeRepo, ws.toJson());
    final recent = [
      repo.ref.fullName,
      for (final r in (prefs.json(PrefKeys.recentRepos) as List? ?? const []))
        if (r != repo.ref.fullName) '$r',
    ].take(8).toList();
    await prefs.setJson(PrefKeys.recentRepos, recent);
  }

  Future<void> switchBranch(String branch) async {
    final ws = state;
    if (ws == null) return;
    await select(ws.repo, branch: branch);
  }

  void clear() {
    state = null;
    ref.read(prefsProvider).remove(PrefKeys.activeRepo);
  }
}

final workspaceProvider = NotifierProvider<WorkspaceController, Workspace?>(WorkspaceController.new);

final branchesProvider = FutureProvider.family<List<String>, RepoRef>((ref, repo) {
  return requireGitHub(ref).branches(repo);
});

final treeProvider = FutureProvider.family<RepoTree, ({RepoRef repo, String branch})>((ref, key) {
  return requireGitHub(ref).tree(key.repo, key.branch);
});
