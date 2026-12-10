/// Riverpod wiring for alerting: persisted rules, channels (secrets in the
/// vault), incident history, the in-app monitor and watchdog management.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../core/storage/prefs.dart';
import '../../core/storage/vault.dart';
import '../../core/util/format.dart';
import '../models.dart';
import '../ops_state.dart';
import '../parsers.dart' show shellQuote;
import '../ssh_service.dart';
import 'alert_engine.dart';
import 'alert_models.dart';
import 'channel_payloads.dart';
import 'channel_sender.dart';
import 'http_check.dart';
import 'uptime.dart';
import 'watchdog_script.dart';

abstract final class AlertKeys {
  static const rules = 'alerts.rules';
  static const channels = 'alerts.channels';
  static const incidents = 'alerts.incidents';
  static const settings = 'alerts.settings';
  static String channelSecret(String id) => 'alerts.channel.$id';
  static String heartbeat(String serverId) => 'alerts.heartbeat.$serverId';
}

// ---------------------------------------------------------------------------
// Rules
// ---------------------------------------------------------------------------

class AlertRulesController extends Notifier<List<AlertRule>> {
  Prefs get _prefs => ref.read(prefsProvider);

  @override
  List<AlertRule> build() => [
    for (final j in (_prefs.json(AlertKeys.rules) as List? ?? const []))
      if (j is Map) ?AlertRule.fromJson(j.cast<String, Object?>()),
  ];

  Future<void> _persist() => _prefs.setJson(AlertKeys.rules, [for (final r in state) r.toJson()]);

  Future<AlertRule> upsert(AlertRule rule) async {
    final r = rule.id.isEmpty ? rule.copyWith(id: newId()) : rule;
    final i = state.indexWhere((e) => e.id == r.id);
    state = i == -1 ? [...state, r] : ([...state]..[i] = r);
    await _persist();
    return r;
  }

  Future<void> remove(String id) async {
    state = state.where((r) => r.id != id).toList();
    await _persist();
  }

  /// Mutes (or unmutes with null) a rule here and on any watchdog running it.
  Future<void> mute(String id, DateTime? until) async {
    final r = state.where((e) => e.id == id).firstOrNull;
    if (r == null) return;
    await upsert(until == null ? r.copyWith(clearMute: true) : r.copyWith(mutedUntil: until));
    final settings = ref.read(alertSettingsProvider);
    for (final serverId in settings.watchdogs.keys) {
      if (r.appliesTo(serverId)) {
        unawaited(ref.read(watchdogControllerProvider).runQuiet(serverId, muteCommand(id, until)));
      }
    }
  }
}

final alertRulesProvider = NotifierProvider<AlertRulesController, List<AlertRule>>(AlertRulesController.new);

// ---------------------------------------------------------------------------
// Channels
// ---------------------------------------------------------------------------

/// Channel metadata in prefs; endpoint URLs, tokens and keys in the vault.
class AlertChannelsController extends Notifier<List<AlertChannel>> {
  Prefs get _prefs => ref.read(prefsProvider);
  Vault get _vault => ref.read(vaultProvider);

  @override
  List<AlertChannel> build() => [
    for (final j in (_prefs.json(AlertKeys.channels) as List? ?? const []))
      if (j is Map) ?AlertChannel.fromJson(j.cast<String, Object?>()),
  ];

  Future<void> _persist() => _prefs.setJson(AlertKeys.channels, [for (final c in state) c.toJson()]);

  Future<AlertChannel> withSecrets(AlertChannel c) async {
    final raw = await _vault.read(AlertKeys.channelSecret(c.id));
    if (raw == null) return c;
    try {
      final m = jsonDecode(raw);
      if (m is Map) return c.copyWith(fields: {for (final e in m.entries) '${e.key}': '${e.value}'});
    } on FormatException {
      // Corrupt entry: treat as unconfigured.
    }
    return c;
  }

  /// Every channel with its secrets attached.
  Future<List<AlertChannel>> loadAll() => Future.wait(state.map(withSecrets));

  Future<AlertChannel> upsert(AlertChannel channel) async {
    final c = channel.id.isEmpty ? channel.copyWith(id: newId()) : channel;
    final meta = c.copyWith(fields: const {});
    final i = state.indexWhere((e) => e.id == c.id);
    state = i == -1 ? [...state, meta] : ([...state]..[i] = meta);
    await _persist();
    final fields = {
      for (final e in c.fields.entries)
        if (e.value.trim().isNotEmpty) e.key: e.value.trim(),
    };
    await _vault.write(AlertKeys.channelSecret(c.id), fields.isEmpty ? null : jsonEncode(fields));
    return c;
  }

  Future<void> remove(String id) async {
    state = state.where((c) => c.id != id).toList();
    await _persist();
    await _vault.delete(AlertKeys.channelSecret(id));
  }

  Future<SendResult> sendTest(AlertChannel channel) =>
      ChannelSender(ref.read(alertHttpClientProvider)).test(channel, DateTime.now());
}

final alertChannelsProvider = NotifierProvider<AlertChannelsController, List<AlertChannel>>(
  AlertChannelsController.new,
);

final alertHttpClientProvider = Provider<http.Client>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return client;
});

// ---------------------------------------------------------------------------
// Settings: phone monitoring, maintenance windows, installed watchdogs
// ---------------------------------------------------------------------------

@immutable
class WatchdogRecord {
  const WatchdogRecord({required this.fingerprint, required this.installedAt, this.scheduler = 'none'});

  final String fingerprint;
  final DateTime installedAt;
  final String scheduler;

  Map<String, Object?> toJson() => {
    'fingerprint': fingerprint,
    'installedAt': installedAt.toIso8601String(),
    'scheduler': scheduler,
  };

  static WatchdogRecord? fromJson(Object? j) {
    if (j is! Map) return null;
    final at = DateTime.tryParse('${j['installedAt']}');
    if (at == null) return null;
    return WatchdogRecord(
      fingerprint: '${j['fingerprint']}',
      installedAt: at,
      scheduler: '${j['scheduler'] ?? 'none'}',
    );
  }
}

@immutable
class AlertSettings {
  const AlertSettings({this.phoneMonitoring = true, this.maintenance = const {}, this.watchdogs = const {}});

  /// Evaluate rules from this device while the app is open.
  final bool phoneMonitoring;

  /// serverId → maintenance window end.
  final Map<String, DateTime> maintenance;

  /// serverId → installed watchdog.
  final Map<String, WatchdogRecord> watchdogs;

  bool inMaintenance(String? serverId, DateTime now) =>
      serverId != null && (maintenance[serverId]?.isAfter(now) ?? false);

  AlertSettings copyWith({
    bool? phoneMonitoring,
    Map<String, DateTime>? maintenance,
    Map<String, WatchdogRecord>? watchdogs,
  }) => AlertSettings(
    phoneMonitoring: phoneMonitoring ?? this.phoneMonitoring,
    maintenance: maintenance ?? this.maintenance,
    watchdogs: watchdogs ?? this.watchdogs,
  );

  Map<String, Object?> toJson() => {
    'phoneMonitoring': phoneMonitoring,
    'maintenance': {for (final e in maintenance.entries) e.key: e.value.toIso8601String()},
    'watchdogs': {for (final e in watchdogs.entries) e.key: e.value.toJson()},
  };

  static AlertSettings fromJson(Object? j) {
    if (j is! Map) return const AlertSettings();
    final m = j['maintenance'];
    final w = j['watchdogs'];
    return AlertSettings(
      phoneMonitoring: j['phoneMonitoring'] as bool? ?? true,
      maintenance: {
        if (m is Map)
          for (final e in m.entries) '${e.key}': ?DateTime.tryParse('${e.value}'),
      },
      watchdogs: {
        if (w is Map)
          for (final e in w.entries) '${e.key}': ?WatchdogRecord.fromJson(e.value),
      },
    );
  }
}

class AlertSettingsController extends Notifier<AlertSettings> {
  Prefs get _prefs => ref.read(prefsProvider);

  @override
  AlertSettings build() => AlertSettings.fromJson(_prefs.json(AlertKeys.settings));

  Future<void> _set(AlertSettings s) async {
    state = s;
    await _prefs.setJson(AlertKeys.settings, s.toJson());
  }

  Future<void> setPhoneMonitoring(bool on) => _set(state.copyWith(phoneMonitoring: on));

  /// Starts (or ends, with null) a maintenance window; pushed to the watchdog.
  Future<void> setMaintenance(String serverId, DateTime? until) async {
    final next = {...state.maintenance}..remove(serverId);
    if (until != null) next[serverId] = until;
    await _set(state.copyWith(maintenance: next));
    if (state.watchdogs.containsKey(serverId)) {
      unawaited(ref.read(watchdogControllerProvider).runQuiet(serverId, maintenanceCommand(until)));
    }
  }

  Future<void> recordWatchdog(String serverId, WatchdogRecord? record) {
    final next = {...state.watchdogs}..remove(serverId);
    if (record != null) next[serverId] = record;
    return _set(state.copyWith(watchdogs: next));
  }
}

final alertSettingsProvider = NotifierProvider<AlertSettingsController, AlertSettings>(AlertSettingsController.new);

// ---------------------------------------------------------------------------
// Incidents
// ---------------------------------------------------------------------------

/// Fired / resolved history, newest first, capped and persisted.
class IncidentsController extends Notifier<List<Incident>> {
  static const max = 200;
  Prefs get _prefs => ref.read(prefsProvider);

  @override
  List<Incident> build() => [
    for (final j in (_prefs.json(AlertKeys.incidents) as List? ?? const []))
      if (j is Map) ?Incident.fromJson(j.cast<String, Object?>()),
  ];

  Future<void> _set(List<Incident> next) async {
    final sorted = [...next]..sort((a, b) => b.firedAt.compareTo(a.firedAt));
    // Keep every open incident, cap closed history.
    var closed = 0;
    state = [
      for (final i in sorted)
        if (i.active || closed++ < max) i,
    ];
    await _prefs.setJson(AlertKeys.incidents, [for (final i in state) i.toJson()]);
  }

  Incident? activeFor(String key) => state.where((i) => i.active && i.dedupKey == key).firstOrNull;

  Future<void> open(Incident incident) => _set([incident, ...state.where((i) => i.id != incident.id)]);

  Future<void> update(Incident incident) => _set([for (final i in state) i.id == incident.id ? incident : i]);

  Future<void> resolve(String key, DateTime at, {String? value, String? detail}) async {
    final open = activeFor(key);
    if (open == null) return;
    await update(open.copyWith(resolvedAt: at, value: value, detail: detail));
  }

  /// Stops reminders here and on the server's watchdog.
  Future<void> acknowledge(String id) async {
    final i = state.where((e) => e.id == id).firstOrNull;
    if (i == null || i.acknowledged) return;
    await update(i.copyWith(acknowledged: true));
    final serverId = i.serverId;
    if (serverId != null && ref.read(alertSettingsProvider).watchdogs.containsKey(serverId)) {
      unawaited(ref.read(watchdogControllerProvider).runQuiet(serverId, ackCommand(i.ruleId)));
    }
  }

  Future<void> clearResolved() => _set(state.where((i) => i.active).toList());

  /// Merges a watchdog's fired / resolved events into the history.
  Future<void> importWatchdogEvents(String serverId, String serverName, List<WatchdogEvent> events) async {
    var next = [...state];
    var changed = false;
    for (final e in events) {
      final key = incidentKey(e.ruleId, serverId);
      final open = next.where((i) => i.active && i.dedupKey == key).firstOrNull;
      if (e.fired) {
        final known = next.any(
          (i) => i.dedupKey == key && i.firedAt.difference(e.at).abs() < const Duration(minutes: 3),
        );
        if (open != null || known) continue;
        next = [
          Incident(
            id: newId(),
            ruleId: e.ruleId,
            serverId: serverId,
            serverName: serverName,
            severity: e.severity,
            title: e.name,
            detail: e.detail,
            firedAt: e.at,
            notified: true,
            source: IncidentSource.watchdog,
          ),
          ...next,
        ];
        changed = true;
      } else if (open != null && !open.firedAt.isAfter(e.at)) {
        next = [for (final i in next) i.id == open.id ? i.copyWith(resolvedAt: e.at, detail: e.detail) : i];
        changed = true;
      }
    }
    if (changed) await _set(next);
  }
}

final incidentsProvider = NotifierProvider<IncidentsController, List<Incident>>(IncidentsController.new);

/// Open incidents, worst first. Watching this starts in-app monitoring.
final activeIncidentsProvider = Provider<List<Incident>>((ref) {
  ref.watch(alertMonitorProvider.select((s) => s.enabled));
  final list = ref.watch(incidentsProvider).where((i) => i.active).toList()
    ..sort((a, b) {
      final s = b.severity.index.compareTo(a.severity.index);
      return s != 0 ? s : b.firedAt.compareTo(a.firedAt);
    });
  return list;
});

/// Open incidents for one server.
final serverIncidentsProvider = Provider.family<List<Incident>, String>(
  (ref, serverId) => ref.watch(activeIncidentsProvider).where((i) => i.serverId == serverId).toList(),
);

// ---------------------------------------------------------------------------
// In-app monitor
// ---------------------------------------------------------------------------

@immutable
class MonitorState {
  const MonitorState({this.enabled = true, this.checking = false, this.lastCycle, this.errors = const {}});

  final bool enabled;
  final bool checking;
  final DateTime? lastCycle;

  /// serverId → last probe error.
  final Map<String, String> errors;

  MonitorState copyWith({bool? enabled, bool? checking, DateTime? lastCycle, Map<String, String>? errors}) =>
      MonitorState(
        enabled: enabled ?? this.enabled,
        checking: checking ?? this.checking,
        lastCycle: lastCycle ?? this.lastCycle,
        errors: errors ?? this.errors,
      );
}

/// Evaluates every rule once a minute while the app is open and notifies
/// channels for servers without a watchdog (the watchdog notifies for those).
class AlertMonitor extends Notifier<MonitorState> {
  static const interval = Duration(seconds: 60);

  /// A watchdog that has not run for this long is reported.
  static const staleAfter = Duration(minutes: 5);

  final _engine = AlertEngine();
  final _restarts = <String, int>{};
  Timer? _timer;
  bool _busy = false;

  @override
  MonitorState build() {
    final enabled = ref.watch(alertSettingsProvider.select((s) => s.phoneMonitoring));
    ref.onDispose(() => _timer?.cancel());
    for (final i in ref.read(incidentsProvider)) {
      if (i.active && i.source == IncidentSource.phone) _engine.restore(i);
    }
    if (enabled) {
      _timer = Timer.periodic(interval, (_) => check());
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (ref.mounted) unawaited(check());
      });
    }
    return MonitorState(enabled: enabled);
  }

  static AlertRule staleRule(String serverId) => AlertRule(
    id: 'watchdog',
    kind: AlertKind.watchdog,
    serverId: serverId,
    severity: Severity.warning,
    consecutive: 2,
    cooldownMinutes: 60,
  );

  /// Runs one evaluation cycle now.
  Future<void> check() async {
    if (_busy || !ref.mounted) return;
    _busy = true;
    state = state.copyWith(checking: true);
    try {
      await _cycle();
    } finally {
      _busy = false;
      if (ref.mounted) state = state.copyWith(checking: false, lastCycle: DateTime.now());
    }
  }

  Future<void> _cycle() async {
    final rules = ref.read(alertRulesProvider).where((r) => r.enabled).toList();
    final servers = ref.read(serversProvider);
    final settings = ref.read(alertSettingsProvider);
    final samples = <(AlertRule, String?, CheckSample)>[];
    final errors = <String, String>{};

    var probed = 0;
    Future<void> probeServer(ServerProfile s) async {
      final side = serverSideRules(rules, s.id);
      final unreachable = rules.where(
        (r) => r.kind == AlertKind.unreachable && (r.serverId == null || r.serverId == s.id),
      );
      final hasWatchdog = settings.watchdogs.containsKey(s.id);
      if (side.isEmpty && unreachable.isEmpty && !hasWatchdog) return;
      probed++;
      final script = buildProbeScript(
        side,
        previousRestarts: {for (final r in side) r.id: ?_restarts[incidentKey(r.id, s.id)]},
      );
      try {
        final conn = await ref.read(sshPoolProvider).connect(s.id);
        final out = await conn.run('sh -c ${shellQuote(script)}', timeout: const Duration(seconds: 60));
        final res = parseProbeOutput(out.stdout);
        for (final r in unreachable) {
          samples.add((r, s.id, CheckSample(status: SampleStatus.ok, detail: '${s.endpoint} reachable')));
        }
        for (final r in side) {
          final sample = res.samples[r.id] ?? const CheckSample.noData('not measured');
          if (r.kind == AlertKind.container && sample.value != null) {
            _restarts[incidentKey(r.id, s.id)] = sample.value!.round();
          }
          samples.add((r, s.id, sample));
        }
        if (hasWatchdog) {
          final age = res.watchdogAge;
          samples.add((
            staleRule(s.id),
            s.id,
            age == null || age > staleAfter
                ? CheckSample(
                    status: SampleStatus.bad,
                    detail: age == null ? 'Watchdog has never run' : 'Watchdog last ran ${formatDuration(age)} ago',
                  )
                : const CheckSample(status: SampleStatus.ok, detail: 'Watchdog running'),
          ));
        }
      } catch (e) {
        ref.read(sshPoolProvider).drop(s.id);
        errors[s.id] = '$e';
        for (final r in unreachable) {
          samples.add((r, s.id, CheckSample(status: SampleStatus.bad, detail: 'SSH to ${s.endpoint} failed: $e')));
        }
      }
    }

    final client = ref.read(alertHttpClientProvider);
    await Future.wait([
      for (final s in servers) probeServer(s),
      for (final r in rules)
        if (r.kind == AlertKind.http && r.serverId == null)
          runHttpCheck(client, r).then((sample) => samples.add((r, null, sample))),
    ]);
    if (!ref.mounted) return;

    // Every server and every phone check failed at once: most likely the
    // phone is offline, not the fleet. Needs two independent signals; with a
    // single target an outage and a dead phone look the same.
    final phoneChecks = samples.where((x) => x.$2 == null).toList();
    final offline =
        probed + phoneChecks.length >= 2 &&
        errors.length == probed &&
        phoneChecks.every((x) => x.$3.status == SampleStatus.bad);
    if (offline) {
      samples.removeWhere((x) => x.$2 == null || x.$1.kind == AlertKind.unreachable);
    }

    ref.read(uptimeProvider.notifier).record(samples);

    final now = DateTime.now();
    final incidents = ref.read(incidentsProvider.notifier);
    final transitions = <AlertTransition>[];
    for (final (rule, serverId, sample) in samples) {
      final key = incidentKey(rule.id, serverId);
      transitions.addAll(
        _engine.evaluate(
          rule,
          serverId,
          sample,
          now,
          suppressed: settings.inMaintenance(serverId, now),
          acknowledged: incidents.activeFor(key)?.acknowledged ?? false,
        ),
      );
    }
    final ruleIds = {for (final r in rules) r.id, 'watchdog'};
    _engine.retain((k) => ruleIds.contains(k.substring(k.indexOf(':') + 1)));
    state = state.copyWith(errors: errors);
    if (transitions.isEmpty) return;
    await _apply(transitions, servers, settings, now);
  }

  Future<void> _apply(
    List<AlertTransition> transitions,
    List<ServerProfile> servers,
    AlertSettings settings,
    DateTime now,
  ) async {
    final incidents = ref.read(incidentsProvider.notifier);
    String nameOf(String? id) => id == null ? 'Phone' : (servers.where((s) => s.id == id).firstOrNull?.name ?? id);
    // Servers with a watchdog notify on their own; the phone covers only
    // what the watchdog cannot see.
    bool phoneSends(AlertTransition t) =>
        t.notify &&
        (t.serverId == null ||
            !settings.watchdogs.containsKey(t.serverId) ||
            t.rule.kind == AlertKind.unreachable ||
            t.rule.kind == AlertKind.watchdog);

    final outgoing = <AlertMessage>[];
    for (final t in transitions) {
      final value = formatRuleValue(t.rule.kind, t.sample.value);
      final detail = t.sample.detail.isEmpty ? t.rule.describe : t.sample.detail;
      final sends = phoneSends(t);
      switch (t.type) {
        case TransitionType.fired:
          await incidents.open(
            Incident(
              id: newId(),
              ruleId: t.rule.id,
              serverId: t.serverId,
              serverName: nameOf(t.serverId),
              kind: t.rule.kind,
              severity: t.rule.severity,
              title: t.rule.title,
              value: value,
              detail: detail,
              firedAt: now,
              notified: sends,
            ),
          );
        case TransitionType.reminder:
          final open = incidents.activeFor(t.key);
          if (open != null) await incidents.update(open.copyWith(notified: true, value: value, detail: detail));
        case TransitionType.resolved:
          await incidents.resolve(t.key, now, value: value, detail: detail);
      }
      if (!sends) continue;
      final state = t.type == TransitionType.resolved ? MessageState.resolved : MessageState.firing;
      outgoing.add(
        AlertMessage(
          state: state,
          severity: t.rule.severity,
          title: AlertMessage.titleFor(state, t.rule.severity, nameOf(t.serverId), t.rule.title),
          text: detail,
          server: nameOf(t.serverId),
          rule: t.rule.title,
          value: value.isEmpty ? '-' : value,
          at: now.toUtc().toIso8601String(),
          dedupKey: t.key,
        ),
      );
    }
    if (outgoing.isEmpty) return;
    final channels = await ref.read(alertChannelsProvider.notifier).loadAll();
    final sender = ChannelSender(ref.read(alertHttpClientProvider));
    await Future.wait([
      for (final (channel, message) in planDeliveries(channels, outgoing))
        sender.send(channel, buildChannelRequest(channel, message)),
    ]);
  }
}

final alertMonitorProvider = NotifierProvider<AlertMonitor, MonitorState>(AlertMonitor.new);

// ---------------------------------------------------------------------------
// Watchdog management over SSH
// ---------------------------------------------------------------------------

class WatchdogController {
  WatchdogController(this._ref);

  final Ref _ref;

  Future<SshConnection> _conn(String serverId) => _ref.read(sshPoolProvider).connect(serverId);

  Future<WatchdogSpec> spec(String serverId) async {
    final server = _ref.read(serversProvider.notifier).byId(serverId);
    if (server == null) throw const SshException('Unknown server.');
    return WatchdogSpec(
      serverId: serverId,
      serverName: server.name,
      rules: _ref.read(alertRulesProvider),
      channels: await _ref.read(alertChannelsProvider.notifier).loadAll(),
      heartbeatUrl: await heartbeatUrl(serverId) ?? '',
    );
  }

  Future<String?> heartbeatUrl(String serverId) => _ref.read(vaultProvider).read(AlertKeys.heartbeat(serverId));

  Future<void> setHeartbeatUrl(String serverId, String? url) =>
      _ref.read(vaultProvider).write(AlertKeys.heartbeat(serverId), url);

  /// Uploads config (secrets over stdin), writes the script and schedules it.
  /// Returns the scheduler used.
  Future<String> install(String serverId) async {
    final s = await spec(serverId);
    final conn = await _conn(serverId);
    await _uploadConfig(conn, buildWatchdogConfig(s));
    final res = await conn.run(installCommand(buildWatchdogScript(s)), timeout: const Duration(seconds: 90));
    final scheduler = RegExp(r'scheduler=(\w+)').firstMatch(res.stdout)?.group(1) ?? 'none';
    if (!res.ok) {
      throw SshException(
        scheduler == 'none'
            ? 'Installed, but neither a systemd user timer nor crontab is available to schedule it.'
            : 'Install failed: ${res.combined}',
      );
    }
    await _ref
        .read(alertSettingsProvider.notifier)
        .recordWatchdog(
          serverId,
          WatchdogRecord(fingerprint: s.fingerprint, installedAt: DateTime.now(), scheduler: scheduler),
        );
    final settings = _ref.read(alertSettingsProvider);
    final until = settings.maintenance[serverId];
    if (until != null && until.isAfter(DateTime.now())) await runQuiet(serverId, maintenanceCommand(until));
    for (final r in s.effectiveRules) {
      if (r.isMuted(DateTime.now())) await runQuiet(serverId, muteCommand(r.id, r.mutedUntil));
    }
    _ref.invalidate(watchdogStatusProvider(serverId));
    return scheduler;
  }

  Future<void> uninstall(String serverId) async {
    final conn = await _conn(serverId);
    final res = await conn.run(uninstallCommand);
    if (!res.ok) throw SshException('Uninstall failed: ${res.combined}');
    await _ref.read(alertSettingsProvider.notifier).recordWatchdog(serverId, null);
    _ref.invalidate(watchdogStatusProvider(serverId));
  }

  /// `watchdog.sh --test`: posts a test message from the server itself.
  Future<CommandResult> test(String serverId) async =>
      (await _conn(serverId)).run(testCommand, timeout: const Duration(seconds: 90));

  /// Best-effort command (ack / mute / maintenance files); errors ignored.
  Future<void> runQuiet(String serverId, String command) async {
    try {
      await (await _conn(serverId)).run(command, timeout: const Duration(seconds: 20));
    } catch (_) {
      // The phone keeps its own state; the watchdog catches up on reinstall.
    }
  }

  /// Writes `watchdog.conf` by feeding a shell over a PTY, so secrets never
  /// appear in a process command line on the server.
  Future<void> _uploadConfig(SshConnection conn, String content) async {
    final rand = math.Random.secure();
    final marker = 'SLASH_EOF_${List.generate(12, (_) => rand.nextInt(16).toRadixString(16)).join()}';
    final done = RegExp('${marker}_RC_(\\d+)');
    final shell = await conn.shell(width: 200, height: 50);
    final out = StringBuffer();
    final result = Completer<int>();
    final sub = shell.stdout.listen((data) {
      out.write(utf8.decode(data, allowMalformed: true));
      final m = done.firstMatch(out.toString());
      if (m != null && !result.isCompleted) result.complete(int.parse(m.group(1)!));
    });
    try {
      shell.write('exec /bin/sh\n');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      shell.write(configUploadScript(content, marker));
      final rc = await result.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw const SshException('Timed out writing the watchdog config.'),
      );
      if (rc != 0) throw const SshException('Could not write the watchdog config (is base64 installed?).');
    } finally {
      shell.write('exit\n');
      await sub.cancel();
      shell.close();
    }
  }
}

final watchdogControllerProvider = Provider<WatchdogController>(WatchdogController.new);

/// Live `--status` for one server; also merges its events into the history.
final watchdogStatusProvider = FutureProvider.autoDispose.family<WatchdogStatus, String>((ref, serverId) async {
  final conn = await ref.read(sshPoolProvider).connect(serverId);
  final res = await conn.run(statusCommand, timeout: const Duration(seconds: 30));
  final status = parseWatchdogStatus(res.stdout);
  final settingsCtrl = ref.read(alertSettingsProvider.notifier);
  final record = ref.read(alertSettingsProvider).watchdogs[serverId];
  if (!status.installed && record != null) {
    await settingsCtrl.recordWatchdog(serverId, null);
  } else if (status.installed && (record == null || record.fingerprint != status.fingerprint)) {
    await settingsCtrl.recordWatchdog(
      serverId,
      WatchdogRecord(
        fingerprint: status.fingerprint ?? '',
        installedAt: record?.installedAt ?? status.lastRun ?? DateTime.now(),
        scheduler: status.scheduler,
      ),
    );
  }
  if (status.events.isNotEmpty) {
    final name = ref.read(serversProvider.notifier).byId(serverId)?.name ?? serverId;
    await ref.read(incidentsProvider.notifier).importWatchdogEvents(serverId, name, status.events);
  }
  return status;
});

/// Fingerprint the watchdog on [serverId] would have if reinstalled now;
/// differs from the installed one when rules or channels changed.
final watchdogFingerprintProvider = FutureProvider.autoDispose.family<String, String>((ref, serverId) async {
  ref
    ..watch(alertRulesProvider)
    ..watch(alertChannelsProvider);
  return (await ref.read(watchdogControllerProvider).spec(serverId)).fingerprint;
});
