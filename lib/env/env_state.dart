import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ops/audit.dart';
import '../core/storage/prefs.dart';
import '../github/github_state.dart';
import '../ops/ops_state.dart';
import '../ops/slashd/slashd_state.dart';
import '../sandbox/checkout.dart';
import '../sandbox/native_exec_stub.dart' if (dart.library.io) '../sandbox/native_exec_io.dart' as native;
import '../sandbox/vfs.dart';
import '../sandbox/workspace_env.dart';
import 'command_policy.dart';
import 'environment.dart';
import 'server_env.dart';

// ---------------------------------------------------------------- policies

/// How much each environment's agent may do without asking.
class ExecPolicies extends Notifier<Map<String, ExecPolicy>> {
  static const _key = 'env.policies';

  @override
  Map<String, ExecPolicy> build() {
    final raw = ref.read(prefsProvider).json(_key);
    return {
      if (raw is Map)
        for (final MapEntry(:key, :value) in raw.entries) '$key': ExecPolicy.parse('$value'),
    };
  }

  ExecPolicy of(String envId) => state[envId] ?? ExecPolicy.autoReadOnly;

  void set(String envId, ExecPolicy policy) {
    state = {...state, envId: policy};
    ref.read(prefsProvider).setJson(_key, {for (final e in state.entries) e.key: e.value.name});
  }
}

final execPoliciesProvider = NotifierProvider<ExecPolicies, Map<String, ExecPolicy>>(ExecPolicies.new);

// ----------------------------------------------------------------- dossiers

/// What the agent has learned about each environment, as markdown bullets.
/// Injected into every session that works there.
class Dossiers extends Notifier<Map<String, String>> {
  static const _key = 'env.dossiers';

  @override
  Map<String, String> build() {
    final raw = ref.read(prefsProvider).json(_key);
    return {
      if (raw is Map)
        for (final MapEntry(:key, :value) in raw.entries) '$key': '$value',
    };
  }

  String of(String envId) => state[envId] ?? '';

  void add(String envId, String note) {
    final line = note.trim().replaceAll('\n', ' ');
    if (line.isEmpty) return;
    final existing = of(envId).split('\n').where((l) => l.trim().isNotEmpty).toList();
    if (existing.any((l) => l.substring(2).trim() == line)) return;
    final next = [...existing, '- $line'];
    // Keep it bounded: newest facts win.
    set(envId, next.skip((next.length - 60).clamp(0, next.length)).join('\n'));
  }

  void set(String envId, String text) {
    state = {...state, envId: text.trim()};
    ref.read(prefsProvider).setJson(_key, state);
  }
}

final dossiersProvider = NotifierProvider<Dossiers, Map<String, String>>(Dossiers.new);

// ----------------------------------------------------------------- journals

/// Persisted change journals, one per environment.
final journalProvider = Provider.family<ChangeJournal, String>((ref, envId) {
  final prefs = ref.read(prefsProvider);
  final key = 'env.journal.$envId';
  final journal = ChangeJournal.fromJson(prefs.json(key));
  journal.onChanged = (j) {
    prefs.setJson(key, j.toJson());
    ref.read(journalRevisionProvider.notifier).bump();
  };
  return journal;
});

/// Bumps whenever any journal changes, so change lists can rebuild.
class JournalRevision extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final journalRevisionProvider = NotifierProvider<JournalRevision, int>(JournalRevision.new);

// ------------------------------------------------------------------ servers

/// One live environment per server; keeps its working directory.
final serverEnvProvider = Provider.family<ServerEnvironment?, String>((ref, serverId) {
  final server = ref.watch(serversProvider.select((list) => list.where((s) => s.id == serverId).firstOrNull));
  if (server == null) return null;
  final id = 'server:$serverId';
  return ServerEnvironment(
    server: server,
    pool: ref.read(sshPoolProvider),
    policy: ref.watch(execPoliciesProvider.select((m) => m[id] ?? ExecPolicy.autoReadOnly)),
    journal: ref.read(journalProvider(id)),
    slashd: () => ref.read(slashdProvider(serverId).future),
    onExec: (command, r) => ref.read(auditLogProvider.notifier).record(
      serverId: server.id,
      serverName: server.name,
      source: AuditSource.agent,
      command: command,
      exitCode: r.exitCode,
      elapsed: r.elapsed,
    ),
  );
});

// ---------------------------------------------------------------- workspace

enum WorkspacePhase { unavailable, none, checkingOut, ready, failed }

class WorkspaceState {
  const WorkspaceState(this.phase, {this.env, this.progress, this.error});

  final WorkspacePhase phase;
  final WorkspaceEnvironment? env;
  final CheckoutProgress? progress;
  final String? error;
}

/// The on-device checkout of the active repository, if any.
class LocalWorkspace extends Notifier<WorkspaceState> {
  @override
  WorkspaceState build() {
    final ws = ref.watch(workspaceProvider);
    ref.watch(serversProvider);
    if (kIsWeb) return const WorkspaceState(WorkspacePhase.unavailable, error: 'On-device workspaces need the mobile or desktop app.');
    if (ws == null) return const WorkspaceState(WorkspacePhase.none);
    _load();
    return const WorkspaceState(WorkspacePhase.none);
  }

  String get _slug {
    final ws = ref.read(workspaceProvider)!;
    return '${ws.ref.owner}__${ws.ref.name}@${ws.branch.replaceAll('/', '_')}';
  }

  Future<String> _dir() async => '${await native.appStorageDir()}/workspaces/$_slug';

  Future<void> _load() async {
    final ws = ref.read(workspaceProvider);
    if (ws == null) return;
    final dir = await _dir();
    final meta = Vfs.disk(dir);
    final sha = await meta.readText('meta/base-sha');
    if (sha == null) return;
    if (ref.read(workspaceProvider) != ws) return;
    state = WorkspaceState(WorkspacePhase.ready, env: _env(dir, sha.trim()));
  }

  WorkspaceEnvironment _env(String dir, String sha) {
    final ws = ref.read(workspaceProvider)!;
    final id = 'workspace:${ws.ref.fullName}@${ws.branch}';
    return WorkspaceEnvironment(
      repo: ws.ref,
      branch: ws.branch,
      baseSha: sha,
      work: Vfs.disk('$dir/work'),
      base: Vfs.disk('$dir/base'),
      policy: ref.read(execPoliciesProvider.notifier).of(id),
      journal: ref.read(journalProvider(id)),
      pool: ref.read(sshPoolProvider),
      servers: ref.read(serversProvider),
    );
  }

  /// Downloads the repository into app storage (replacing any old checkout).
  Future<void> checkout() async {
    final ws = ref.read(workspaceProvider);
    final gh = ref.read(githubSessionProvider).value;
    if (ws == null || gh == null) return;
    state = const WorkspaceState(WorkspacePhase.checkingOut, progress: CheckoutProgress('Resolving'));
    try {
      final dir = await _dir();
      final root = Vfs.disk(dir);
      await root.delete('work', recursive: true);
      await root.delete('base', recursive: true);
      final sha = await ref.read(githubProvider)!.branchHead(ws.ref, ws.branch);
      await checkoutTarball(
        token: gh.token,
        repo: ws.ref,
        ref: sha,
        base: Vfs.disk('$dir/base'),
        work: Vfs.disk('$dir/work'),
        onProgress: (p) => state = WorkspaceState(WorkspacePhase.checkingOut, progress: p),
      );
      await root.writeText('meta/base-sha', sha);
      state = WorkspaceState(WorkspacePhase.ready, env: _env(dir, sha));
    } catch (e) {
      state = WorkspaceState(WorkspacePhase.failed, error: '$e');
    }
  }

  Future<void> remove() async {
    if (ref.read(workspaceProvider) == null) return;
    final dir = await _dir();
    final parent = dir.substring(0, dir.lastIndexOf('/'));
    await Vfs.disk(parent).delete(_slug, recursive: true);
    state = const WorkspaceState(WorkspacePhase.none);
  }
}

final localWorkspaceProvider = NotifierProvider<LocalWorkspace, WorkspaceState>(LocalWorkspace.new);
