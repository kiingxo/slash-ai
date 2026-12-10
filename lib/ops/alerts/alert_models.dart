/// Alerting data model: rules, channels, incidents and check samples.
///
/// Everything here is plain immutable data with JSON round-trips so it can be
/// persisted in prefs (channel secrets live in the vault, see
/// `AlertChannel.fields`).
library;

import 'package:flutter/foundation.dart';

enum Severity {
  info,
  warning,
  critical;

  String get label => name.toUpperCase();

  static Severity parse(Object? v) => Severity.values.asNameMap()['$v'] ?? Severity.warning;
}

/// What a rule measures.
enum AlertKind {
  /// SSH connection failures, seen from the phone.
  unreachable,
  cpu,
  memory,
  disk,
  load,
  service,
  container,
  http,
  tls,

  /// TCP reachability of another host, checked from a server.
  tcp,

  /// Synthetic: the server's watchdog stopped running (seen by the phone).
  watchdog;

  String get label => switch (this) {
    unreachable => 'Unreachable',
    cpu => 'CPU',
    memory => 'Memory',
    disk => 'Disk',
    load => 'Load',
    service => 'Service',
    container => 'Container',
    http => 'Endpoint',
    tls => 'TLS cert',
    tcp => 'TCP port',
    watchdog => 'Watchdog',
  };

  /// Compared against a numeric threshold (value above threshold = breach).
  bool get isThreshold => this == cpu || this == memory || this == disk || this == load;

  /// Measured on the host itself, so a fleet-wide rule applies to every server.
  bool get isHostMetric => isThreshold || this == service || this == container;

  /// Checks that run *from* a server towards a target (or from the phone).
  bool get isRemoteCheck => this == http || this == tls || this == tcp;

  String get unit => switch (this) {
    cpu || memory || disk => '%',
    tls => 'd',
    http => 'ms',
    _ => '',
  };

  static AlertKind? parse(Object? v) => AlertKind.values.asNameMap()['$v'];
}

/// One alert rule. [serverId] null = fleet-wide for host metrics, or "from
/// this phone" for HTTP checks.
@immutable
class AlertRule {
  const AlertRule({
    required this.id,
    required this.kind,
    this.name = '',
    this.serverId,
    this.severity = Severity.warning,
    this.enabled = true,
    this.threshold = 0,
    this.target = '',
    this.forMinutes = 0,
    this.consecutive = 1,
    this.recoverAfter = 1,
    this.hysteresis,
    this.cooldownMinutes = 10,
    this.renotifyMinutes = 0,
    this.notifyResolved = true,
    this.mutedUntil,
    this.expectStatus = 0,
    this.bodyContains = '',
    this.maxLatencyMs = 0,
    this.timeoutSeconds = 10,
  });

  final String id;
  final AlertKind kind;
  final String name;
  final String? serverId;
  final Severity severity;
  final bool enabled;

  /// Percent for cpu/memory/disk, absolute for load, days for tls.
  final double threshold;

  /// Mount (disk), unit (service), container name, URL (http),
  /// host[:port] (tls, tcp).
  final String target;

  /// Breach must persist this long before firing.
  final int forMinutes;

  /// Consecutive bad samples needed before firing.
  final int consecutive;

  /// Consecutive good samples needed before resolving.
  final int recoverAfter;

  /// Threshold kinds only: a firing alert resolves once the value drops below
  /// `threshold - hysteresis`. Null uses [defaultHysteresis].
  final double? hysteresis;

  /// Minimum gap between two "firing" notifications for this rule and server.
  final int cooldownMinutes;

  /// Re-send while still firing; 0 = never.
  final int renotifyMinutes;
  final bool notifyResolved;
  final DateTime? mutedUntil;

  /// HTTP: expected status, 0 = any 2xx/3xx.
  final int expectStatus;
  final String bodyContains;
  final int maxLatencyMs;
  final int timeoutSeconds;

  double get effectiveHysteresis => hysteresis ?? defaultHysteresis(kind, threshold);

  static double defaultHysteresis(AlertKind kind, double threshold) => switch (kind) {
    AlertKind.cpu || AlertKind.memory || AlertKind.disk => 3,
    AlertKind.load => threshold * 0.1,
    _ => 0,
  };

  bool isMuted(DateTime now) => mutedUntil != null && mutedUntil!.isAfter(now);

  /// Human title: explicit name, else derived from kind and parameters.
  String get title => name.trim().isNotEmpty ? name.trim() : describe;

  String get describe {
    final t = _num(threshold);
    final dur = forMinutes > 0 ? ' for ${forMinutes}m' : '';
    return switch (kind) {
      AlertKind.unreachable => 'Unreachable ${consecutive}x',
      AlertKind.cpu => 'CPU > $t%$dur',
      AlertKind.memory => 'Memory > $t%$dur',
      AlertKind.disk => 'Disk ${target.isEmpty ? '/' : target} > $t%$dur',
      AlertKind.load => 'Load > $t$dur',
      AlertKind.service => 'Service $target down',
      AlertKind.container => 'Container $target down',
      AlertKind.http => 'Endpoint ${_hostOf(target)} down',
      AlertKind.tls => 'TLS $target expires < ${t}d',
      AlertKind.tcp => 'TCP $target closed',
      AlertKind.watchdog => 'Watchdog not running',
    };
  }

  static String _hostOf(String url) {
    final u = Uri.tryParse(url);
    return u == null || u.host.isEmpty ? url : '${u.host}${u.path.length > 1 ? u.path : ''}';
  }

  /// Does this rule apply to [serverId]'s host metrics / server-side checks?
  bool appliesTo(String serverId) => this.serverId == serverId || (this.serverId == null && kind.isHostMetric);

  AlertRule copyWith({
    String? id,
    AlertKind? kind,
    String? name,
    String? serverId,
    bool clearServer = false,
    Severity? severity,
    bool? enabled,
    double? threshold,
    String? target,
    int? forMinutes,
    int? consecutive,
    int? recoverAfter,
    double? hysteresis,
    bool clearHysteresis = false,
    int? cooldownMinutes,
    int? renotifyMinutes,
    bool? notifyResolved,
    DateTime? mutedUntil,
    bool clearMute = false,
    int? expectStatus,
    String? bodyContains,
    int? maxLatencyMs,
    int? timeoutSeconds,
  }) => AlertRule(
    id: id ?? this.id,
    kind: kind ?? this.kind,
    name: name ?? this.name,
    serverId: clearServer ? null : (serverId ?? this.serverId),
    severity: severity ?? this.severity,
    enabled: enabled ?? this.enabled,
    threshold: threshold ?? this.threshold,
    target: target ?? this.target,
    forMinutes: forMinutes ?? this.forMinutes,
    consecutive: consecutive ?? this.consecutive,
    recoverAfter: recoverAfter ?? this.recoverAfter,
    hysteresis: clearHysteresis ? null : (hysteresis ?? this.hysteresis),
    cooldownMinutes: cooldownMinutes ?? this.cooldownMinutes,
    renotifyMinutes: renotifyMinutes ?? this.renotifyMinutes,
    notifyResolved: notifyResolved ?? this.notifyResolved,
    mutedUntil: clearMute ? null : (mutedUntil ?? this.mutedUntil),
    expectStatus: expectStatus ?? this.expectStatus,
    bodyContains: bodyContains ?? this.bodyContains,
    maxLatencyMs: maxLatencyMs ?? this.maxLatencyMs,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'name': name,
    'serverId': serverId,
    'severity': severity.name,
    'enabled': enabled,
    'threshold': threshold,
    'target': target,
    'forMinutes': forMinutes,
    'consecutive': consecutive,
    'recoverAfter': recoverAfter,
    'hysteresis': hysteresis,
    'cooldownMinutes': cooldownMinutes,
    'renotifyMinutes': renotifyMinutes,
    'notifyResolved': notifyResolved,
    'mutedUntil': mutedUntil?.toIso8601String(),
    'expectStatus': expectStatus,
    'bodyContains': bodyContains,
    'maxLatencyMs': maxLatencyMs,
    'timeoutSeconds': timeoutSeconds,
  };

  static AlertRule? fromJson(Map<String, Object?> j) {
    final kind = AlertKind.parse(j['kind']);
    if (kind == null) return null;
    int i(String k, int d) => (j[k] as num?)?.toInt() ?? d;
    return AlertRule(
      id: '${j['id']}',
      kind: kind,
      name: '${j['name'] ?? ''}',
      serverId: j['serverId'] as String?,
      severity: Severity.parse(j['severity']),
      enabled: j['enabled'] as bool? ?? true,
      threshold: (j['threshold'] as num?)?.toDouble() ?? 0,
      target: '${j['target'] ?? ''}',
      forMinutes: i('forMinutes', 0),
      consecutive: i('consecutive', 1),
      recoverAfter: i('recoverAfter', 1),
      hysteresis: (j['hysteresis'] as num?)?.toDouble(),
      cooldownMinutes: i('cooldownMinutes', 10),
      renotifyMinutes: i('renotifyMinutes', 0),
      notifyResolved: j['notifyResolved'] as bool? ?? true,
      mutedUntil: DateTime.tryParse('${j['mutedUntil'] ?? ''}'),
      expectStatus: i('expectStatus', 0),
      bodyContains: '${j['bodyContains'] ?? ''}',
      maxLatencyMs: i('maxLatencyMs', 0),
      timeoutSeconds: i('timeoutSeconds', 10),
    );
  }
}

/// Ready-made starting points for the rule editor.
@immutable
class RulePreset {
  const RulePreset(this.label, this.rule);

  final String label;
  final AlertRule rule;

  static const all = [
    RulePreset('Disk > 85%', AlertRule(id: '', kind: AlertKind.disk, target: '/', threshold: 85)),
    RulePreset(
      'CPU > 90% for 5m',
      AlertRule(id: '', kind: AlertKind.cpu, threshold: 90, forMinutes: 5, recoverAfter: 2),
    ),
    RulePreset(
      'Memory > 90% for 5m',
      AlertRule(id: '', kind: AlertKind.memory, threshold: 90, forMinutes: 5, recoverAfter: 2),
    ),
    RulePreset('Service down', AlertRule(id: '', kind: AlertKind.service, severity: Severity.critical, consecutive: 2)),
    RulePreset(
      'Container down',
      AlertRule(id: '', kind: AlertKind.container, severity: Severity.critical, consecutive: 2),
    ),
    RulePreset(
      'Endpoint down',
      AlertRule(id: '', kind: AlertKind.http, severity: Severity.critical, consecutive: 2, recoverAfter: 2),
    ),
    RulePreset('TLS < 14 days', AlertRule(id: '', kind: AlertKind.tls, threshold: 14, renotifyMinutes: 1440)),
    RulePreset(
      'Unreachable 3x',
      AlertRule(id: '', kind: AlertKind.unreachable, severity: Severity.critical, consecutive: 3),
    ),
  ];
}

enum ChannelType {
  slack,
  teams,
  discord,
  telegram,
  ntfy,
  pagerduty,
  webhook;

  String get label => switch (this) {
    slack => 'Slack',
    teams => 'Microsoft Teams',
    discord => 'Discord',
    telegram => 'Telegram',
    ntfy => 'ntfy',
    pagerduty => 'PagerDuty',
    webhook => 'Webhook',
  };

  /// Field keys this type needs; values are stored in the vault.
  List<ChannelField> get fields => switch (this) {
    slack => const [ChannelField.url('Incoming webhook URL', hint: 'https://hooks.slack.com/services/…')],
    teams => const [
      ChannelField.url('Workflows webhook URL', hint: 'https://…logic.azure.com/… or …powerplatform.com/…'),
    ],
    discord => const [ChannelField.url('Webhook URL', hint: 'https://discord.com/api/webhooks/…')],
    telegram => const [
      ChannelField('token', 'Bot token', hint: '123456:ABC-DEF…'),
      ChannelField('chat', 'Chat id', hint: '-1001234567890 or @channel'),
    ],
    ntfy => const [
      ChannelField.url('Topic URL', hint: 'https://ntfy.sh/my-alerts'),
      ChannelField('token', 'Access token', hint: 'tk_… (optional)', optional: true),
    ],
    pagerduty => const [ChannelField('key', 'Routing key', hint: 'Events API v2 integration key')],
    webhook => const [
      ChannelField.url('URL', hint: 'https://example.com/hooks/slash'),
      ChannelField(
        'headers',
        'Headers',
        hint: 'Authorization: Bearer …  (one per line)',
        optional: true,
        multiline: true,
      ),
      ChannelField('secret', 'HMAC secret', hint: 'Signs X-Slash-Signature (optional)', optional: true),
    ],
  };

  static ChannelType? parse(Object? v) => ChannelType.values.asNameMap()['$v'];
}

@immutable
class ChannelField {
  const ChannelField(this.key, this.label, {this.hint = '', this.optional = false, this.multiline = false});
  const ChannelField.url(this.label, {this.hint = ''}) : key = 'url', optional = false, multiline = false;

  final String key;
  final String label;
  final String hint;
  final bool optional;
  final bool multiline;

  /// Returns an error message, or null when valid.
  String? validate(ChannelType type, String value) {
    final v = value.trim();
    if (v.isEmpty) return optional ? null : 'Required';
    switch (key) {
      case 'url':
        final u = Uri.tryParse(v);
        if (u == null || !u.hasAuthority || (u.scheme != 'https' && u.scheme != 'http')) {
          return 'Enter a full http(s) URL';
        }
        if (type == ChannelType.slack && u.host != 'hooks.slack.com') return 'Expected a hooks.slack.com URL';
        if (type == ChannelType.discord && !u.path.contains('/api/webhooks/')) return 'Expected a Discord webhook URL';
        if (type == ChannelType.ntfy && u.pathSegments.where((s) => s.isNotEmpty).isEmpty) return 'Include the topic';
      case 'token' when type == ChannelType.telegram:
        if (!RegExp(r'^\d+:[A-Za-z0-9_-]{20,}$').hasMatch(v)) return 'Looks like 123456:ABC… from @BotFather';
      case 'chat':
        if (!RegExp(r'^(-?\d+|@[A-Za-z0-9_]{4,})$').hasMatch(v)) return 'Numeric id or @channelname';
      case 'key':
        if (!RegExp(r'^[A-Za-z0-9]{32}$').hasMatch(v)) return '32-character integration key';
      case 'headers':
        for (final line in v.split('\n').where((l) => l.trim().isNotEmpty)) {
          if (!RegExp(r'^[A-Za-z0-9-]+:\s*\S').hasMatch(line.trim())) return 'Use "Name: value" per line';
        }
    }
    return null;
  }
}

/// A notification destination. Secrets ([fields]) are kept in the vault and
/// only attached in memory.
@immutable
class AlertChannel {
  const AlertChannel({
    required this.id,
    required this.type,
    required this.name,
    this.enabled = true,
    this.minSeverity = Severity.warning,
    this.fields = const {},
  });

  final String id;
  final ChannelType type;
  final String name;
  final bool enabled;
  final Severity minSeverity;
  final Map<String, String> fields;

  String field(String key) => fields[key]?.trim() ?? '';

  bool accepts(Severity s) => enabled && s.index >= minSeverity.index;

  bool get configured => type.fields.every((f) => f.validate(type, field(f.key)) == null);

  AlertChannel copyWith({
    String? id,
    ChannelType? type,
    String? name,
    bool? enabled,
    Severity? minSeverity,
    Map<String, String>? fields,
  }) => AlertChannel(
    id: id ?? this.id,
    type: type ?? this.type,
    name: name ?? this.name,
    enabled: enabled ?? this.enabled,
    minSeverity: minSeverity ?? this.minSeverity,
    fields: fields ?? this.fields,
  );

  /// Metadata only; never includes [fields].
  Map<String, Object?> toJson() => {
    'id': id,
    'type': type.name,
    'name': name,
    'enabled': enabled,
    'minSeverity': minSeverity.name,
  };

  static AlertChannel? fromJson(Map<String, Object?> j) {
    final type = ChannelType.parse(j['type']);
    if (type == null) return null;
    return AlertChannel(
      id: '${j['id']}',
      type: type,
      name: '${j['name'] ?? type.label}',
      enabled: j['enabled'] as bool? ?? true,
      minSeverity: Severity.parse(j['minSeverity']),
    );
  }
}

enum IncidentSource { phone, watchdog }

/// One fired alert, open until [resolvedAt] is set. Stable id per firing.
@immutable
class Incident {
  const Incident({
    required this.id,
    required this.ruleId,
    required this.serverId,
    required this.severity,
    required this.title,
    required this.firedAt,
    this.serverName = '',
    this.kind,
    this.value = '',
    this.detail = '',
    this.resolvedAt,
    this.acknowledged = false,
    this.notified = false,
    this.source = IncidentSource.phone,
  });

  final String id;
  final String ruleId;

  /// Null for phone-only checks (e.g. an HTTP check without a server).
  final String? serverId;
  final String serverName;
  final AlertKind? kind;
  final Severity severity;
  final String title;
  final String value;
  final String detail;
  final DateTime firedAt;
  final DateTime? resolvedAt;
  final bool acknowledged;

  /// Whether channels were told it fired (resolve is only sent if so).
  final bool notified;
  final IncidentSource source;

  bool get active => resolvedAt == null;

  /// Stable across channels and runs: `host:rule`.
  String get dedupKey => incidentKey(ruleId, serverId);

  Incident copyWith({String? value, String? detail, DateTime? resolvedAt, bool? acknowledged, bool? notified}) =>
      Incident(
        id: id,
        ruleId: ruleId,
        serverId: serverId,
        serverName: serverName,
        kind: kind,
        severity: severity,
        title: title,
        value: value ?? this.value,
        detail: detail ?? this.detail,
        firedAt: firedAt,
        resolvedAt: resolvedAt ?? this.resolvedAt,
        acknowledged: acknowledged ?? this.acknowledged,
        notified: notified ?? this.notified,
        source: source,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'ruleId': ruleId,
    'serverId': serverId,
    'serverName': serverName,
    'kind': kind?.name,
    'severity': severity.name,
    'title': title,
    'value': value,
    'detail': detail,
    'firedAt': firedAt.toIso8601String(),
    'resolvedAt': resolvedAt?.toIso8601String(),
    'acknowledged': acknowledged,
    'notified': notified,
    'source': source.name,
  };

  static Incident? fromJson(Map<String, Object?> j) {
    final fired = DateTime.tryParse('${j['firedAt']}');
    if (fired == null) return null;
    return Incident(
      id: '${j['id']}',
      ruleId: '${j['ruleId']}',
      serverId: j['serverId'] as String?,
      serverName: '${j['serverName'] ?? ''}',
      kind: AlertKind.parse(j['kind']),
      severity: Severity.parse(j['severity']),
      title: '${j['title'] ?? ''}',
      value: '${j['value'] ?? ''}',
      detail: '${j['detail'] ?? ''}',
      firedAt: fired,
      resolvedAt: DateTime.tryParse('${j['resolvedAt'] ?? ''}'),
      acknowledged: j['acknowledged'] as bool? ?? false,
      notified: j['notified'] as bool? ?? false,
      source: IncidentSource.values.asNameMap()['${j['source']}'] ?? IncidentSource.phone,
    );
  }
}

/// `host:rule`, used as the dedup key everywhere (engine, PagerDuty, watchdog).
String incidentKey(String ruleId, String? serverId) => '${serverId ?? 'phone'}:$ruleId';

/// Outcome of one measurement.
enum SampleStatus { ok, bad, noData }

/// One measurement for one rule. Threshold kinds carry a [value] and leave
/// the verdict to the engine; boolean kinds carry [status].
@immutable
class CheckSample {
  const CheckSample({this.status, this.value, this.detail = ''});
  const CheckSample.noData([this.detail = '']) : status = SampleStatus.noData, value = null;

  final SampleStatus? status;
  final double? value;
  final String detail;
}

String _num(double v) => v == v.roundToDouble() ? '${v.toInt()}' : v.toStringAsFixed(1);

/// Formats a rule value with its unit ("91%", "2.4", "12d", "830ms").
String formatRuleValue(AlertKind kind, double? v) => v == null ? '' : '${_num(v)}${kind.unit}';
