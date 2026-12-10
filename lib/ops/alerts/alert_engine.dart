/// Pure alert evaluation: feed samples over time, get fired / resolved /
/// reminder transitions with duration, consecutive-count, hysteresis,
/// cooldown and mute semantics. No I/O, no clocks — `now` is passed in.
library;

import 'package:flutter/foundation.dart';

import 'alert_models.dart';

enum TransitionType { fired, reminder, resolved }

@immutable
class AlertTransition {
  const AlertTransition({
    required this.type,
    required this.rule,
    required this.serverId,
    required this.at,
    required this.sample,
    required this.notify,
    required this.firedAt,
  });

  final TransitionType type;
  final AlertRule rule;
  final String? serverId;
  final DateTime at;
  final CheckSample sample;

  /// Whether channels should hear about it (false when muted, in cooldown or
  /// for a resolve of an incident that was never announced).
  final bool notify;

  /// When the incident started.
  final DateTime firedAt;

  String get key => incidentKey(rule.id, serverId);
}

/// Per rule-and-server bookkeeping.
class _RuleState {
  int bad = 0;
  int good = 0;
  DateTime? breachSince;
  bool firing = false;
  DateTime? firedAt;
  DateTime? lastNotified;

  /// Channels were told about the current incident.
  bool announced = false;
}

class AlertEngine {
  final _states = <String, _RuleState>{};

  bool isFiring(String key) => _states[key]?.firing ?? false;

  /// Re-seeds state from a persisted open incident so an app restart does not
  /// re-announce it.
  void restore(Incident open) {
    final s = _states.putIfAbsent(open.dedupKey, _RuleState.new)
      ..firing = true
      ..firedAt = open.firedAt
      ..announced = open.notified
      ..bad = 1 << 20
      ..breachSince = open.firedAt;
    if (open.notified) s.lastNotified = open.firedAt;
  }

  /// Drops state for keys no longer evaluated (rule deleted / disabled).
  void retain(bool Function(String key) keep) => _states.removeWhere((k, _) => !keep(k));

  /// The verdict for one sample. Threshold rules compare [CheckSample.value];
  /// while firing they only clear below `threshold - hysteresis`.
  static SampleStatus judge(AlertRule rule, CheckSample s, {bool firing = false}) {
    if (s.status == SampleStatus.noData) return SampleStatus.noData;
    final v = s.value;
    if (rule.kind.isThreshold) {
      if (v == null) return s.status ?? SampleStatus.noData;
      final limit = firing ? rule.threshold - rule.effectiveHysteresis : rule.threshold;
      return v > limit ? SampleStatus.bad : SampleStatus.ok;
    }
    if (rule.kind == AlertKind.tls) {
      if (s.status == SampleStatus.bad || v == null) return s.status ?? SampleStatus.noData;
      return v < rule.threshold ? SampleStatus.bad : SampleStatus.ok;
    }
    return s.status ?? SampleStatus.noData;
  }

  /// Feeds one sample. [suppressed] mutes notifications (maintenance window,
  /// acknowledged reminders) without stopping evaluation.
  List<AlertTransition> evaluate(
    AlertRule rule,
    String? serverId,
    CheckSample sample,
    DateTime now, {
    bool suppressed = false,
    bool acknowledged = false,
  }) {
    final key = incidentKey(rule.id, serverId);
    final st = _states.putIfAbsent(key, _RuleState.new);
    final verdict = judge(rule, sample, firing: st.firing);
    final quiet = suppressed || rule.isMuted(now);
    AlertTransition t(TransitionType type, bool notify) => AlertTransition(
      type: type,
      rule: rule,
      serverId: serverId,
      at: now,
      sample: sample,
      notify: notify,
      firedAt: st.firedAt ?? now,
    );

    switch (verdict) {
      case SampleStatus.noData:
        return const [];
      case SampleStatus.bad:
        st
          ..bad += 1
          ..good = 0
          ..breachSince ??= now;
        if (!st.firing) {
          final held = now.difference(st.breachSince!) >= Duration(minutes: rule.forMinutes);
          if (st.bad < rule.consecutive.clamp(1, 1000) || !held) return const [];
          final cooled =
              st.lastNotified == null || now.difference(st.lastNotified!) >= Duration(minutes: rule.cooldownMinutes);
          final notify = !quiet && cooled;
          st
            ..firing = true
            ..firedAt = now
            ..announced = notify;
          if (notify) st.lastNotified = now;
          return [t(TransitionType.fired, notify)];
        }
        // Still firing: announce late (mute / cooldown ended) or remind.
        if (quiet || acknowledged) return const [];
        final last = st.lastNotified;
        final lateAnnounce =
            !st.announced && (last == null || now.difference(last) >= Duration(minutes: rule.cooldownMinutes));
        final remind =
            st.announced &&
            rule.renotifyMinutes > 0 &&
            last != null &&
            now.difference(last) >= Duration(minutes: rule.renotifyMinutes);
        if (!lateAnnounce && !remind) return const [];
        st
          ..announced = true
          ..lastNotified = now;
        return [t(TransitionType.reminder, true)];
      case SampleStatus.ok:
        st
          ..good += 1
          ..bad = 0
          ..breachSince = null;
        if (!st.firing || st.good < rule.recoverAfter.clamp(1, 1000)) return const [];
        final notify = st.announced && rule.notifyResolved && !quiet;
        final out = t(TransitionType.resolved, notify);
        st
          ..firing = false
          ..announced = false
          ..firedAt = null;
        return [out];
    }
  }
}
