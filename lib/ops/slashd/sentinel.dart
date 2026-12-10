/// The server-side sentinel: config built from the app's alert rules and
/// channels, and the incidents it reports back. See native/slashd/PROTOCOL.md.
library;

import '../../ai/providers/catalog.dart';
import '../alerts/alert_models.dart';

/// AI settings to hand the sentinel. The key itself goes to `ai.key`, never
/// into `sentinel.json`.
class SentinelAi {
  const SentinelAi({required this.provider, required this.model, this.baseUrl});

  /// `anthropic` or `openai` (any OpenAI-compatible endpoint).
  final String provider;
  final String model;
  final String? baseUrl;

  /// Null when [config] can't run on a server (no key, or a local endpoint).
  static SentinelAi? from(ProviderConfig config) {
    if (!config.isReady || !(config.apiKey?.isNotEmpty ?? false)) return null;
    final base = config.baseUrl?.trim();
    if (base != null && base.isNotEmpty && RegExp(r'//(localhost|127\.|\[::1\])').hasMatch(base)) return null;
    return SentinelAi(
      provider: config.info.kind == ProviderKind.anthropic ? 'anthropic' : 'openai',
      model: config.model,
      baseUrl: base == null || base.isEmpty
          ? (config.info.kind == ProviderKind.anthropic ? null : config.effectiveBaseUrl)
          : base,
    );
  }
}

String _ruleId(String id) {
  final s = id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  return s.isEmpty ? 'rule' : (s.length > 64 ? s.substring(0, 64) : s);
}

(String, int) _hostPort(String target, int fallback) {
  final t = target.trim().replaceFirst(RegExp(r'^[a-z]+://'), '').split('/').first;
  final i = t.lastIndexOf(':');
  if (i > 0 && !t.substring(0, i).contains(':')) {
    return (t.substring(0, i), int.tryParse(t.substring(i + 1)) ?? fallback);
  }
  return (t, fallback);
}

/// One app rule as a sentinel rule, or null for kinds only the phone can see
/// (unreachable, watchdog). [cores] converts an absolute load threshold to
/// the sentinel's percent-of-cores.
Map<String, Object?>? sentinelRule(AlertRule r, {int cores = 1}) {
  final base = <String, Object?>{
    'id': _ruleId(r.id),
    'name': r.title,
    'severity': r.severity.name,
    if (!r.enabled) 'enabled': false,
    if (r.forMinutes > 0) 'for_minutes': r.forMinutes,
  };
  final t = r.target.trim();
  switch (r.kind) {
    case AlertKind.cpu || AlertKind.memory:
      return {...base, 'kind': r.kind.name, 'threshold': r.threshold, 'clear_margin': r.effectiveHysteresis};
    case AlertKind.disk:
      return {
        ...base,
        'kind': 'disk',
        'mount': t.isEmpty ? '/' : t,
        'threshold': r.threshold,
        'clear_margin': r.effectiveHysteresis,
      };
    case AlertKind.load:
      final pct = (r.threshold / (cores < 1 ? 1 : cores) * 100).roundToDouble();
      return {
        ...base,
        'kind': 'load',
        'threshold': pct,
        'clear_margin': (r.effectiveHysteresis / (cores < 1 ? 1 : cores) * 100).roundToDouble(),
      };
    case AlertKind.service:
      if (t.isEmpty) return {...base, 'kind': 'service_failed'};
      return {
        ...base,
        'kind': 'service_failed',
        'units': [t],
      };
    case AlertKind.container:
      return {
        ...base,
        'kind': 'container',
        'names': [t.isEmpty ? '*' : t],
      };
    case AlertKind.http:
      if (t.isEmpty) return null;
      return {
        ...base,
        'kind': 'http',
        'url': t.contains('://') ? t : 'https://$t',
        if (r.expectStatus > 0) 'expect_status': r.expectStatus,
        if (r.maxLatencyMs > 0) 'max_latency_ms': r.maxLatencyMs,
        if (r.bodyContains.isNotEmpty) 'contains': r.bodyContains,
        'timeout_s': r.timeoutSeconds.clamp(1, 60),
      };
    case AlertKind.tls:
      if (t.isEmpty) return null;
      final (host, port) = _hostPort(t, 443);
      return {
        ...base,
        'kind': 'cert',
        'host': host,
        'port': port,
        'days_left': r.threshold <= 0 ? 14 : r.threshold.round(),
      };
    case AlertKind.tcp:
      final (host, port) = _hostPort(t, 0);
      if (host.isEmpty || port <= 0) return null;
      return {...base, 'kind': 'tcp', 'host': host, 'port': port};
    case AlertKind.unreachable || AlertKind.watchdog:
      return null;
  }
}

Map<String, Object?>? sentinelChannel(AlertChannel c) {
  if (!c.configured) return null;
  final f = c.fields;
  String? v(String k) => (f[k]?.trim().isEmpty ?? true) ? null : f[k]!.trim();
  return {
    'id': _ruleId(c.id),
    'name': c.name,
    'kind': c.type.name,
    'min_severity': c.minSeverity.name,
    if (!c.enabled) 'enabled': false,
    for (final k in const ['url', 'token', 'chat', 'key', 'secret', 'headers'])
      if (v(k) != null) k: v(k),
  };
}

/// The whole `sentinel.json` for one server.
Map<String, Object?> sentinelConfig({
  required String serverId,
  required String serverName,
  required List<AlertRule> rules,
  required List<AlertChannel> channels,
  int cores = 1,
  DateTime? maintenanceUntil,
  SentinelAi? ai,
  String? heartbeatUrl,
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  final applicable = rules.where((r) => r.appliesTo(serverId) || (r.serverId == null && r.kind.isRemoteCheck)).toList();
  final out = <Map<String, Object?>>[];
  final seen = <String>{};
  for (final r in applicable) {
    final m = sentinelRule(r, cores: cores);
    if (m == null || !seen.add('${m['id']}')) continue;
    out.add(m);
  }
  return {
    'server_id': serverId,
    'server_name': serverName,
    if (maintenanceUntil != null && maintenanceUntil.isAfter(at))
      'maintenance_until': maintenanceUntil.millisecondsSinceEpoch ~/ 1000,
    'muted_rules': [
      for (final r in applicable)
        if (r.isMuted(at)) _ruleId(r.id),
    ],
    if (heartbeatUrl != null && heartbeatUrl.isNotEmpty) 'heartbeat_url': heartbeatUrl,
    'rules': out,
    'channels': [for (final c in channels) ?sentinelChannel(c)],
    'ai': ai == null
        ? {'enabled': false}
        : {'enabled': true, 'provider': ai.provider, 'model': ai.model, if (ai.baseUrl != null) 'base_url': ai.baseUrl},
  };
}

/// Rules the sentinel can't take, with why, for the UI.
List<String> sentinelSkipped(List<AlertRule> rules, String serverId) => [
  for (final r in rules)
    if ((r.appliesTo(serverId) || r.serverId == null) && sentinelRule(r) == null)
      '${r.title}: ${r.kind == AlertKind.unreachable || r.kind == AlertKind.watchdog ? 'only the phone can see this' : 'needs a target'}',
];

// ── Incidents ────────────────────────────────────────────────────────────

DateTime? _ts(Object? v) => v is num ? DateTime.fromMillisecondsSinceEpoch((v * 1000).round()) : null;

class SuggestedFix {
  const SuggestedFix({required this.description, required this.commands, required this.risk});

  final String description;
  final List<String> commands;
  final String risk;
}

class Investigation {
  const Investigation(this.raw);

  final Map<String, Object?> raw;

  String get status => '${raw['status'] ?? 'pending'}';
  bool get done => status == 'done';
  bool get busy => status == 'pending' || status == 'running';
  String? get error => raw['error'] as String?;
  String get summary => '${raw['summary'] ?? ''}';
  String get likelyCause => '${raw['likely_cause'] ?? ''}';
  List<String> get evidence => [for (final e in (raw['evidence'] as List? ?? const [])) '$e'];
  double? get confidence => (raw['confidence'] as num?)?.toDouble();
  String get model => '${raw['model'] ?? ''}';

  SuggestedFix? get fix {
    final f = raw['suggested_fix'];
    if (f is! Map) return null;
    return SuggestedFix(
      description: '${f['description'] ?? ''}',
      commands: [for (final c in (f['commands'] as List? ?? const [])) '$c'],
      risk: '${f['risk'] ?? 'unknown'}',
    );
  }
}

/// An incident opened by a server's sentinel.
class SentinelIncident {
  const SentinelIncident(this.raw);

  final Map<String, Object?> raw;

  String get id => '${raw['id']}';
  String get title => '${raw['title'] ?? raw['rule_name'] ?? 'Incident'}';
  String get detail => '${raw['detail'] ?? ''}';
  String get value => '${raw['value'] ?? ''}';
  String get ruleId => '${raw['rule_id'] ?? ''}';
  Severity get severity => Severity.parse(raw['severity']);
  DateTime get firedAt => _ts(raw['fired_at']) ?? DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? get resolvedAt => _ts(raw['resolved_at']);
  DateTime get updatedAt => _ts(raw['updated_at']) ?? firedAt;
  bool get open => raw['resolved_at'] == null;
  bool get acknowledged => raw['acknowledged'] == true;
  bool get test => raw['test'] == true;
  String? get suppressed => raw['suppressed'] as String?;
  int get events => (raw['events'] as num?)?.toInt() ?? 1;

  Investigation? get investigation {
    final i = raw['investigation'];
    return i is Map ? Investigation(i.cast<String, Object?>()) : null;
  }

  List<({String channel, bool ok, String? error})> get deliveries => [
    for (final d in (raw['deliveries'] as List? ?? const []))
      if (d is Map) (channel: '${d['channel_id']}', ok: d['ok'] == true, error: d['error'] as String?),
  ];

  /// Plain-text report, for the clipboard or an agent prompt.
  String get report {
    final inv = investigation;
    final fix = inv?.fix;
    return [
      '[${severity.label}] $title${open ? '' : ' (resolved)'}',
      if (detail.isNotEmpty) detail,
      'Fired ${firedAt.toLocal()}',
      if (inv != null && inv.done) ...[
        '',
        'Diagnosis: ${inv.summary}',
        if (inv.likelyCause.isNotEmpty) 'Likely cause: ${inv.likelyCause}',
        for (final e in inv.evidence) '- $e',
        if (fix != null) ...[
          'Suggested fix (${fix.risk} risk): ${fix.description}',
          for (final c in fix.commands) '  \$ $c',
        ],
      ],
    ].join('\n');
  }
}

/// A rule's live state from `sentinel.status`.
class SentinelRuleState {
  const SentinelRuleState(this.raw);

  final Map<String, Object?> raw;

  String get id => '${raw['id']}';
  String get name => '${raw['name'] ?? raw['id']}';
  String get state => '${raw['state'] ?? 'waiting'}';
  String? get error => raw['error'] as String?;
  List<String> get firing => [for (final s in (raw['firing_subjects'] as List? ?? const [])) '$s'];
  String get observation {
    final obs = raw['observations'] as List? ?? const [];
    return obs
        .whereType<Map<Object?, Object?>>()
        .map((o) => '${o['subject'] ?? ''} ${o['value'] ?? ''}'.trim())
        .where((s) => s.isNotEmpty)
        .take(3)
        .join(' · ');
  }
}

class SentinelStatus {
  const SentinelStatus(this.raw);

  final Map<String, Object?> raw;

  bool get running => raw['running'] == true;
  bool get daemonRunning => raw['daemon_running'] == true;
  Map<String, Object?> get _config => (raw['config'] as Map? ?? const {}).cast<String, Object?>();
  bool get configured => _config['exists'] == true;
  List<String> get errors => [
    for (final e in (_config['errors'] as List? ?? const []))
      e is Map ? '${e['path'] ?? ''}: ${e['message'] ?? ''}' : '$e',
  ];
  List<String> get warnings => [
    for (final e in (_config['warnings'] as List? ?? const [])) e is Map ? '${e['message'] ?? e}' : '$e',
  ];
  Map<String, Object?> get ai => (_config['ai'] as Map? ?? const {}).cast<String, Object?>();
  bool get aiOn => ai['enabled'] == true && ai['key_present'] == true;
  int get openIncidents => (raw['open_incidents'] as num?)?.toInt() ?? 0;
  DateTime? get lastEvaluation => _ts(raw['last_evaluation']);
  List<SentinelRuleState> get rules => [
    for (final r in (raw['rules'] as List? ?? const []))
      if (r is Map) SentinelRuleState(r.cast<String, Object?>()),
  ];
}

/// Shell commands that register this server's slashd MCP with a coding
/// agent on the user's laptop, over SSH.
Map<String, String> mcpSetupCommands({
  required String user,
  required String host,
  int port = 22,
  bool allowWrites = false,
  bool allowExec = false,
}) {
  final flags = [if (allowWrites) '--allow-writes', if (allowExec) '--allow-exec'].join(' ');
  final ssh = 'ssh -T${port == 22 ? '' : ' -p $port'} $user@$host';
  final remote = '~/.slash/bin/slashd mcp${flags.isEmpty ? '' : ' $flags'}';
  final name = 'slashd-${host.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '-')}';
  return {
    'Claude Code': 'claude mcp add --transport stdio --scope user $name -- $ssh $remote',
    'Codex': 'codex mcp add $name -- $ssh $remote',
    'Gemini CLI': 'gemini mcp add -s user $name $ssh $remote',
  };
}
