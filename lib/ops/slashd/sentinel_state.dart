import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/ai_settings.dart';
import '../alerts/alerts_state.dart';
import '../ops_state.dart';
import 'sentinel.dart';
import 'slashd_client.dart';
import 'slashd_state.dart';

/// Talks to one server's sentinel through slashd.
class SentinelService {
  SentinelService(this._ref, this.serverId);

  final Ref _ref;
  final String serverId;

  Future<SlashdHandle> _handle() async {
    final h = await _ref.read(slashdProvider(serverId).future);
    if (h == null) throw StateError('slashd is not installed on this server yet.');
    if (!h.supports('sentinel.status')) {
      throw StateError('This server runs slashd ${h.hello.version}. Update it to get the sentinel.');
    }
    return h;
  }

  String _dir(SlashdHandle h) => '${h.hello.raw['slash_dir'] ?? '${h.hello.raw['home'] ?? '~'}/.slash'}';

  /// Builds `sentinel.json` from this app's rules and channels.
  Future<Map<String, Object?>> buildConfig({required bool withAi}) async {
    final h = await _handle();
    final server = _ref.read(serversProvider).firstWhere((s) => s.id == serverId);
    final ai = withAi ? _ai() : null;
    return sentinelConfig(
      serverId: serverId,
      serverName: server.name,
      rules: _ref.read(alertRulesProvider),
      channels: await _ref.read(alertChannelsProvider.notifier).loadAll(),
      cores: (h.hello.raw['cores'] as num?)?.toInt() ?? 1,
      maintenanceUntil: _ref.read(alertSettingsProvider).maintenance[serverId],
      ai: ai?.$1,
      heartbeatUrl: await _ref.read(watchdogControllerProvider).heartbeatUrl(serverId),
    );
  }

  (SentinelAi, String)? _ai() {
    final settings = _ref.read(aiSettingsProvider).value;
    if (settings == null) return null;
    for (final c in [settings.active, ...settings.ready]) {
      final ai = SentinelAi.from(c);
      if (ai != null) return (ai, c.apiKey!);
    }
    return null;
  }

  /// Which AI the sentinel would use, for the consent text.
  String? get aiLabel {
    final settings = _ref.read(aiSettingsProvider).value;
    if (settings == null) return null;
    for (final c in [settings.active, ...settings.ready]) {
      if (SentinelAi.from(c) != null) return '${c.info.name} · ${c.model}';
    }
    return null;
  }

  /// Validates, then writes the config (and, with [withAi], the key) at 0600.
  /// The daemon picks it up within seconds, no restart.
  Future<Map<String, Object?>> push({required bool withAi}) async {
    final h = await _handle();
    final cfg = await buildConfig(withAi: withAi);
    final v = await h.client.callMap('sentinel.validate', {'config': cfg});
    if (v['ok'] != true) {
      final errs = [
        for (final e in (v['errors'] as List? ?? const [])) e is Map ? '${e['path']}: ${e['message']}' : '$e',
      ];
      throw StateError('The server rejected the config:\n${errs.join('\n')}');
    }
    final dir = _dir(h);
    final key = withAi ? _ai()?.$2 : null;
    if (key != null) {
      await h.client.callMap('fs.write', {
        'path': '$dir/ai.key',
        'content': key,
        'mode': '600',
        'mkdirs': true,
        'reason': 'sentinel AI key (from Slash)',
      });
    } else {
      try {
        await h.client.callMap('fs.delete', {'path': '$dir/ai.key', 'reason': 'sentinel AI turned off'});
      } on SlashdError {
        // Not there: nothing to revoke.
      }
    }
    await h.client.callMap('fs.write', {
      'path': '$dir/sentinel.json',
      'content': const JsonEncoder.withIndent('  ').convert(cfg),
      'mode': '600',
      'mkdirs': true,
      'reason': 'alert rules and channels from Slash',
    });
    return v;
  }

  Future<SentinelStatus> status() async => SentinelStatus(await (await _handle()).client.callMap('sentinel.status'));

  /// Sends a test alert to every channel, optionally with a short AI run.
  Future<Map<String, Object?>> test({bool ai = false}) async =>
      (await _handle()).client.callMap('sentinel.test', {'ai': ai}, const Duration(minutes: 4));

  Future<List<SentinelIncident>> incidents({int limit = 50}) async {
    final r = await (await _handle()).client.callMap('incidents.list', {'limit': limit});
    return [
      for (final i in (r['incidents'] as List? ?? const []))
        if (i is Map) SentinelIncident(i.cast<String, Object?>()),
    ];
  }

  Future<SentinelIncident> ack(String id, {bool ack = true}) async =>
      SentinelIncident(await (await _handle()).client.callMap('incidents.ack', {'id': id, 'ack': ack}));

  Future<SentinelIncident> investigate(String id) async => SentinelIncident(
    await (await _handle()).client.callMap('incidents.investigate', {'id': id}, const Duration(minutes: 12)),
  );

  /// Live incident updates.
  Stream<SentinelIncident> watch() async* {
    final h = await _handle();
    final since = DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000;
    await for (final e in h.client.stream('incidents.watch', {'since': since})) {
      final i = e is Map ? e['incident'] : null;
      if (i is Map) yield SentinelIncident(i.cast<String, Object?>());
    }
  }
}

final sentinelServiceProvider = Provider.family<SentinelService, String>((ref, id) => SentinelService(ref, id));

/// Incidents from one server's sentinel, kept live while watched.
class SentinelIncidents extends AsyncNotifier<List<SentinelIncident>> {
  SentinelIncidents(this.serverId);

  final String serverId;

  @override
  Future<List<SentinelIncident>> build() async {
    final svc = ref.read(sentinelServiceProvider(serverId));
    final first = await svc.incidents();
    final sub = svc.watch().listen(_merge, onError: (_) {});
    ref.onDispose(sub.cancel);
    return first;
  }

  void _merge(SentinelIncident i) {
    final list = [...?state.value];
    final at = list.indexWhere((x) => x.id == i.id);
    if (at == -1) {
      list.insert(0, i);
    } else {
      list[at] = i;
    }
    list.sort((a, b) => b.firedAt.compareTo(a.firedAt));
    state = AsyncData(list);
  }

  Future<void> ack(String id) async => _merge(await ref.read(sentinelServiceProvider(serverId)).ack(id));

  Future<void> investigate(String id) async =>
      _merge(await ref.read(sentinelServiceProvider(serverId)).investigate(id));
}

final sentinelIncidentsProvider = AsyncNotifierProvider.autoDispose
    .family<SentinelIncidents, List<SentinelIncident>, String>(SentinelIncidents.new);

final sentinelStatusProvider = FutureProvider.autoDispose.family<SentinelStatus, String>(
  (ref, id) => ref.read(sentinelServiceProvider(id)).status(),
);
