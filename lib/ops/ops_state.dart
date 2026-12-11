import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/storage/prefs.dart';
import '../core/storage/vault.dart';
import '../core/util/format.dart';
import 'models.dart';
import 'ssh_service.dart';

/// Saved servers (metadata in prefs, secrets in the vault).
class ServersController extends Notifier<List<ServerProfile>> {
  Prefs get _prefs => ref.read(prefsProvider);
  Vault get _vault => ref.read(vaultProvider);

  @override
  List<ServerProfile> build() => [
    for (final j in (_prefs.json(PrefKeys.servers) as List? ?? const []))
      if (j is Map) ServerProfile.fromJson(j.cast<String, Object?>()),
  ];

  Future<void> _persist() => _prefs.setJson(PrefKeys.servers, [for (final s in state) s.toJson()]);

  ServerProfile? byId(String id) => state.where((s) => s.id == id).firstOrNull;

  ServerProfile? byName(String nameOrHost) {
    final q = nameOrHost.toLowerCase();
    return state.where((s) => s.name.toLowerCase() == q || s.host.toLowerCase() == q).firstOrNull;
  }

  Future<ServerProfile> upsert(
    ServerProfile server, {
    String? password,
    String? privateKey,
    String? passphrase,
  }) async {
    final s = server.id.isEmpty ? server.copyWithId(newId()) : server;
    final index = state.indexWhere((e) => e.id == s.id);
    state = index == -1 ? [...state, s] : ([...state]..[index] = s);
    await _persist();
    if (password != null || privateKey != null) {
      await _vault.write(VaultKeys.serverSecret(s.id), s.auth == SshAuth.password ? password : privateKey);
    }
    if (passphrase != null) await _vault.write(VaultKeys.serverPassphrase(s.id), passphrase);
    ref.read(sshPoolProvider).drop(s.id);
    return s;
  }

  Future<void> remove(String id) async {
    state = state.where((s) => s.id != id).toList();
    await _persist();
    await _prefs.remove(PrefKeys.lastSnapshot(id));
    _lastTelemetry.remove(id);
    await _vault.delete(VaultKeys.serverSecret(id));
    await _vault.delete(VaultKeys.serverPassphrase(id));
    ref.read(sshPoolProvider).drop(id);
  }

  Future<void> pinHostKey(String id, String? fingerprint) async {
    final s = byId(id);
    if (s == null) return;
    state = [
      for (final e in state)
        if (e.id == id) e.copyWith(hostKey: fingerprint, clearHostKey: fingerprint == null) else e,
    ];
    await _persist();
  }

  Future<SshSecret> secret(ServerProfile s) async {
    final value = await _vault.read(VaultKeys.serverSecret(s.id));
    return s.auth == SshAuth.password
        ? SshSecret(password: value)
        : SshSecret(privateKey: value, passphrase: await _vault.read(VaultKeys.serverPassphrase(s.id)));
  }
}

extension on ServerProfile {
  ServerProfile copyWithId(String id) => ServerProfile(
    id: id,
    name: name,
    host: host,
    port: port,
    username: username,
    auth: auth,
    tags: tags,
    hostKey: hostKey,
  );
}

final serversProvider = NotifierProvider<ServersController, List<ServerProfile>>(ServersController.new);

/// UI hook for trust-on-first-use; the app shell installs a dialog here.
class HostKeyPrompt {
  TrustHostKey? handler;
}

final hostKeyPromptProvider = Provider<HostKeyPrompt>((ref) => HostKeyPrompt());

/// Keeps one connection per server and reconnects on demand.
class SshPool {
  SshPool(this._ref);

  final Ref _ref;
  final _connections = <String, SshConnection>{};
  final _pending = <String, Future<SshConnection>>{};

  Future<SshConnection> connect(String serverId) {
    final existing = _connections[serverId];
    if (existing != null && !existing.isClosed) return Future.value(existing);
    // A block body: `=> _pending.remove(..)` would hand whenComplete the
    // pending future itself to wait on, and it would never complete.
    return _pending[serverId] ??= _open(serverId).whenComplete(() {
      _pending.remove(serverId);
    });
  }

  Future<SshConnection> _open(String serverId) async {
    final servers = _ref.read(serversProvider.notifier);
    final server = servers.byId(serverId);
    if (server == null) throw const SshException('Unknown server.');
    final conn = await SshConnection.open(
      server,
      await servers.secret(server),
      trust: (s, fp) async {
        final prompt = _ref.read(hostKeyPromptProvider).handler;
        return prompt == null ? false : prompt(s, fp);
      },
      onPinned: (fp) => servers.pinHostKey(serverId, fp),
    );
    _connections[serverId] = conn;
    return conn;
  }

  void drop(String serverId) => _connections.remove(serverId)?.close();

  void dispose() {
    for (final c in _connections.values) {
      c.close();
    }
    _connections.clear();
  }
}

final sshPoolProvider = Provider<SshPool>((ref) {
  final pool = SshPool(ref);
  ref.onDispose(pool.dispose);
  return pool;
});

/// Rolling metrics for one server, refreshed while watched.
class ServerTelemetry {
  const ServerTelemetry({
    this.snapshot,
    this.cpu = const [],
    this.memory = const [],
    this.disk = const [],
    this.error,
    this.refreshing = false,
    this.stale = false,
  });

  final ServerSnapshot? snapshot;
  final List<double> cpu;
  final List<double> memory;
  final List<double> disk;
  final String? error;
  final bool refreshing;

  /// The snapshot is from an earlier visit; no live reading has arrived yet.
  final bool stale;

  bool get connected => snapshot != null && error == null;

  ServerTelemetry copyWith({
    ServerSnapshot? snapshot,
    List<double>? cpu,
    List<double>? memory,
    List<double>? disk,
    String? error,
    bool clearError = false,
    bool? refreshing,
    bool? stale,
  }) => ServerTelemetry(
    snapshot: snapshot ?? this.snapshot,
    cpu: cpu ?? this.cpu,
    memory: memory ?? this.memory,
    disk: disk ?? this.disk,
    error: clearError ? null : (error ?? this.error),
    refreshing: refreshing ?? this.refreshing,
    stale: stale ?? this.stale,
  );
}

/// Last telemetry per server, so reopening a server shows numbers at once.
final _lastTelemetry = <String, ServerTelemetry>{};

class TelemetryController extends Notifier<ServerTelemetry> {
  TelemetryController(this.serverId);

  final String serverId;
  Timer? _timer;
  var _ticks = 0;
  static const _history = 40;
  static const interval = Duration(seconds: 8);

  /// Every this many ticks the timer runs a full probe; the rest only read
  /// the cheap numbers, so watching a server costs it next to nothing.
  static const fullEvery = 4;

  @override
  ServerTelemetry build() {
    ref.onDispose(() => _timer?.cancel());
    Future.microtask(refresh);
    _timer = Timer.periodic(interval, (_) => refresh(full: ++_ticks % fullEvery == 0));
    final last = _lastTelemetry[serverId];
    if (last != null) return last.copyWith(clearError: true, refreshing: false, stale: true);
    final saved = ServerSnapshot.tryFromJson(ref.read(prefsProvider).json(PrefKeys.lastSnapshot(serverId)));
    return ServerTelemetry(snapshot: saved, stale: saved != null);
  }

  List<double> _push(List<double> list, double v) {
    final next = [...list, v];
    return next.length > _history ? next.sublist(next.length - _history) : next;
  }

  Future<void> refresh({bool full = true}) async {
    if (state.refreshing && state.snapshot != null) return;
    state = state.copyWith(refreshing: true);
    try {
      final conn = await ref
          .read(sshPoolProvider)
          .connect(serverId)
          .timeout(const Duration(seconds: 30), onTimeout: () => throw const SshException('Connection timed out.'));
      final prev = state.snapshot;
      final light = !full && prev != null && !state.stale;
      final probed = await conn.snapshot(light: light);
      final snap = light ? prev.withNumbers(probed) : probed;
      if (!ref.mounted) return;
      state = state.copyWith(
        snapshot: snap,
        cpu: _push(state.cpu, snap.cpuPercent),
        memory: _push(state.memory, snap.memPercent),
        disk: _push(state.disk, snap.diskPercent),
        clearError: true,
        refreshing: false,
        stale: false,
      );
      _lastTelemetry[serverId] = state;
      unawaited(ref.read(prefsProvider).setJson(PrefKeys.lastSnapshot(serverId), snap.toJson()));
    } catch (e) {
      if (!ref.mounted) return;
      ref.read(sshPoolProvider).drop(serverId);
      state = state.copyWith(error: '$e', refreshing: false);
    }
  }
}

final telemetryProvider = NotifierProvider.autoDispose.family<TelemetryController, ServerTelemetry, String>(
  TelemetryController.new,
);

/// Saved runbooks; seeded with starters the first time.
class RunbooksController extends Notifier<List<Runbook>> {
  Prefs get _prefs => ref.read(prefsProvider);

  @override
  List<Runbook> build() {
    final raw = _prefs.json(PrefKeys.runbooks);
    if (raw is! List) return Runbook.starters();
    return [for (final j in raw) if (j is Map) Runbook.fromJson(j.cast<String, Object?>())];
  }

  Future<void> _persist() => _prefs.setJson(PrefKeys.runbooks, [for (final r in state) r.toJson()]);

  Future<void> upsert(Runbook r) async {
    final i = state.indexWhere((e) => e.id == r.id);
    state = i == -1 ? [...state, r] : ([...state]..[i] = r);
    await _persist();
  }

  Future<void> remove(String id) async {
    state = state.where((r) => r.id != id).toList();
    await _persist();
  }
}

final runbooksProvider = NotifierProvider<RunbooksController, List<Runbook>>(RunbooksController.new);
