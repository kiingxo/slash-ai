import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/alerts/alert_models.dart';
import 'package:slash/ops/slashd/sentinel.dart';

void main() {
  const rules = [
    AlertRule(id: 'r.cpu', kind: AlertKind.cpu, threshold: 90, forMinutes: 5),
    AlertRule(id: 'r-load', kind: AlertKind.load, threshold: 8),
    AlertRule(id: 'disk', kind: AlertKind.disk, target: '/var', threshold: 85),
    AlertRule(id: 'svc', kind: AlertKind.service, target: 'nginx', serverId: 's1', severity: Severity.critical),
    AlertRule(id: 'site', kind: AlertKind.http, target: 'https://example.com/health', expectStatus: 200),
    AlertRule(id: 'cert', kind: AlertKind.tls, target: 'example.com:8443', threshold: 10),
    AlertRule(id: 'db', kind: AlertKind.tcp, target: '10.0.0.5:5432', serverId: 's1'),
    AlertRule(id: 'down', kind: AlertKind.unreachable),
    AlertRule(id: 'other', kind: AlertKind.service, target: 'redis', serverId: 's2'),
  ];

  test('maps app rules to sentinel rules', () {
    final cfg = sentinelConfig(serverId: 's1', serverName: 'web-1', rules: rules, channels: const [], cores: 4);
    final byId = {for (final r in cfg['rules']! as List) (r as Map)['id']: r};
    expect(byId.keys, containsAll(['r_cpu', 'r-load', 'disk', 'svc', 'site', 'cert', 'db']));
    expect(byId.containsKey('down'), isFalse, reason: 'only the phone sees unreachable');
    expect(byId.containsKey('other'), isFalse, reason: 'pinned to another server');
    expect(byId['r_cpu']!['for_minutes'], 5);
    expect(byId['r-load']!['threshold'], 200, reason: 'load 8 on 4 cores = 200%');
    expect(byId['disk']!['mount'], '/var');
    expect(byId['svc']!['units'], ['nginx']);
    expect(byId['svc']!['severity'], 'critical');
    expect(byId['site']!['expect_status'], 200);
    expect(byId['cert'], containsPair('port', 8443));
    expect(byId['cert']!['days_left'], 10);
    expect(byId['db'], allOf(containsPair('host', '10.0.0.5'), containsPair('port', 5432)));
    expect(cfg['ai'], {'enabled': false});
  });

  test('channels carry their secrets, unconfigured ones are dropped', () {
    final cfg = sentinelConfig(
      serverId: 's1',
      serverName: 'web-1',
      rules: const [],
      channels: const [
        AlertChannel(
          id: 'a',
          type: ChannelType.slack,
          name: 'Ops',
          fields: {'url': 'https://hooks.slack.com/services/x'},
        ),
        AlertChannel(id: 'b', type: ChannelType.telegram, name: 'TG', fields: {'token': '123456:ABCDEFGHIJKLMNOPQRSTUV', 'chat': '-100'}),
        AlertChannel(id: 'c', type: ChannelType.pagerduty, name: 'PD'),
      ],
      ai: const SentinelAi(provider: 'anthropic', model: 'claude-opus-5-5'),
    );
    final ch = cfg['channels']! as List;
    expect(ch, hasLength(2));
    expect(ch.first, containsPair('kind', 'slack'));
    expect(ch.last, allOf(containsPair('token', '123456:ABCDEFGHIJKLMNOPQRSTUV'), containsPair('chat', '-100')));
    expect(cfg['ai'], {'enabled': true, 'provider': 'anthropic', 'model': 'claude-opus-5-5'});
    expect(cfg.toString(), isNot(contains('api_key')));
  });

  test('muted rules and maintenance', () {
    final now = DateTime(2026, 12, 10);
    final cfg = sentinelConfig(
      serverId: 's1',
      serverName: 'web-1',
      rules: [AlertRule(id: 'm', kind: AlertKind.cpu, threshold: 90, mutedUntil: now.add(const Duration(hours: 1)))],
      channels: const [],
      maintenanceUntil: now.add(const Duration(minutes: 30)),
      now: now,
    );
    expect(cfg['muted_rules'], ['m']);
    expect(cfg['maintenance_until'], now.add(const Duration(minutes: 30)).millisecondsSinceEpoch ~/ 1000);
  });

  test('parses an incident with a diagnosis', () {
    final i = SentinelIncident({
      'id': 'inc_1',
      'title': 'Disk > 85% (/var)',
      'severity': 'critical',
      'fired_at': 1709209800,
      'resolved_at': null,
      'deliveries': [
        {'channel_id': 'ops', 'ok': true},
      ],
      'investigation': {
        'status': 'done',
        'summary': 'Journal filled /var',
        'likely_cause': 'No size cap',
        'evidence': ['journal 9G'],
        'suggested_fix': {
          'description': 'Vacuum',
          'commands': ['journalctl --vacuum-size=500M'],
          'risk': 'low',
        },
        'confidence': 0.8,
      },
    });
    expect(i.open, isTrue);
    expect(i.severity, Severity.critical);
    expect(i.investigation!.done, isTrue);
    expect(i.investigation!.fix!.commands.single, startsWith('journalctl'));
    expect(i.report, contains('Likely cause: No size cap'));
    expect(i.deliveries.single.ok, isTrue);
  });

  test('MCP setup commands go over ssh with the right flags', () {
    final c = mcpSetupCommands(user: 'deploy', host: 'web-1.example.com', port: 2222, allowExec: true);
    expect(
      c['Claude Code'],
      'claude mcp add --transport stdio --scope user slashd-web-1-example-com -- '
      'ssh -T -p 2222 deploy@web-1.example.com ~/.slash/bin/slashd mcp --allow-exec',
    );
    expect(c['Codex'], contains('codex mcp add'));
    expect(c['Gemini CLI'], startsWith('gemini mcp add -s user'));
  });
}
