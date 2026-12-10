import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/prefs.dart';
import 'alert_models.dart';

/// Kinds whose samples mean "is it up": the ones a status page shows.
bool tracksUptime(AlertKind k) => k == AlertKind.http || k == AlertKind.tcp || k == AlertKind.unreachable || k == AlertKind.service || k == AlertKind.container;

/// One day of checks for one target.
class UptimeDay {
  UptimeDay({required this.day, this.ok = 0, this.bad = 0, this.latencySum = 0, this.latencyCount = 0, this.latencyMax = 0});

  /// Days since epoch, local time.
  final int day;
  int ok;
  int bad;
  double latencySum;
  int latencyCount;
  double latencyMax;

  int get total => ok + bad;
  double? get ratio => total == 0 ? null : ok / total;
  double? get latencyAvg => latencyCount == 0 ? null : latencySum / latencyCount;

  List<num> toJson() => [day, ok, bad, latencySum.round(), latencyCount, latencyMax.round()];

  static UptimeDay? fromJson(Object? j) {
    if (j is! List || j.length < 3) return null;
    num at(int i) => i < j.length && j[i] is num ? j[i] as num : 0;
    return UptimeDay(
      day: at(0).toInt(),
      ok: at(1).toInt(),
      bad: at(2).toInt(),
      latencySum: at(3).toDouble(),
      latencyCount: at(4).toInt(),
      latencyMax: at(5).toDouble(),
    );
  }
}

/// Uptime history for one rule on one server (or from the phone).
class UptimeSeries {
  UptimeSeries({required this.key, required this.days, this.recent = const []});

  /// [incidentKey] of the rule and server.
  final String key;

  /// Oldest first, at most [UptimeStore.keepDays].
  final List<UptimeDay> days;

  /// Last latency samples (ms) for a sparkline.
  final List<double> recent;

  static int dayOf(DateTime t) {
    final l = t.toLocal();
    return DateTime.utc(l.year, l.month, l.day).millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  }

  /// Share of checks that succeeded over the last [n] days, or null without data.
  double? uptime(int n, {DateTime? now}) {
    final from = dayOf(now ?? DateTime.now()) - n + 1;
    var ok = 0, total = 0;
    for (final d in days) {
      if (d.day < from) continue;
      ok += d.ok;
      total += d.total;
    }
    return total == 0 ? null : ok / total;
  }

  /// The last [n] days, oldest first, with null where nothing was checked.
  List<UptimeDay?> window(int n, {DateTime? now}) {
    final today = dayOf(now ?? DateTime.now());
    final byDay = {for (final d in days) d.day: d};
    return [for (var i = n - 1; i >= 0; i--) byDay[today - i]];
  }

  double? get p95 {
    if (recent.isEmpty) return null;
    final s = [...recent]..sort();
    return s[math.min(s.length - 1, (s.length * 0.95).floor())];
  }

  Map<String, Object> toJson() => {'d': [for (final d in days) d.toJson()], 'r': [for (final v in recent) v.round()]};

  static UptimeSeries fromJson(String key, Object? j) {
    final m = j is Map ? j : const {};
    return UptimeSeries(
      key: key,
      days: [
        if (m['d'] is List)
          for (final d in m['d'] as List) ?UptimeDay.fromJson(d),
      ],
      recent: [
        if (m['r'] is List)
          for (final v in m['r'] as List)
            if (v is num) v.toDouble(),
      ],
    );
  }
}

/// Records every availability check so you get a status-page style history.
class UptimeStore extends Notifier<Map<String, UptimeSeries>> {
  static const _prefsKey = 'alerts.uptime';
  static const keepDays = 90;
  static const keepRecent = 120;
  Timer? _flush;

  @override
  Map<String, UptimeSeries> build() {
    ref.onDispose(() => _flush?.cancel());
    final raw = ref.read(prefsProvider).json(_prefsKey);
    return {
      if (raw is Map)
        for (final e in raw.entries) '${e.key}': UptimeSeries.fromJson('${e.key}', e.value),
    };
  }

  /// Adds one cycle's results. Samples without data are ignored.
  void record(Iterable<(AlertRule, String?, CheckSample)> samples, {DateTime? at}) {
    final now = at ?? DateTime.now();
    final today = UptimeSeries.dayOf(now);
    final next = {...state};
    var changed = false;
    for (final (rule, serverId, sample) in samples) {
      if (!tracksUptime(rule.kind) || sample.status == null || sample.status == SampleStatus.noData) continue;
      final key = incidentKey(rule.id, serverId);
      final prev = next[key];
      final days = [...?prev?.days.where((d) => d.day > today - keepDays)];
      var day = days.isNotEmpty && days.last.day == today ? days.last : null;
      if (day == null) {
        day = UptimeDay(day: today);
        days.add(day);
      }
      final up = sample.status == SampleStatus.ok;
      if (up) {
        day.ok++;
      } else {
        day.bad++;
      }
      var recent = prev?.recent ?? const <double>[];
      final ms = rule.kind == AlertKind.http && up ? sample.value : null;
      if (ms != null) {
        day.latencySum += ms;
        day.latencyCount++;
        day.latencyMax = math.max(day.latencyMax, ms);
        recent = [...recent, ms];
        if (recent.length > keepRecent) recent = recent.sublist(recent.length - keepRecent);
      }
      next[key] = UptimeSeries(key: key, days: days, recent: recent);
      changed = true;
    }
    if (!changed) return;
    state = next;
    _flush?.cancel();
    _flush = Timer(const Duration(seconds: 3), _save);
  }

  void _save() => ref.read(prefsProvider).setJson(_prefsKey, {for (final e in state.entries) e.key: e.value.toJson()});

  Future<void> forget(String key) async {
    state = {...state}..remove(key);
    _save();
  }
}

final uptimeProvider = NotifierProvider<UptimeStore, Map<String, UptimeSeries>>(UptimeStore.new);
