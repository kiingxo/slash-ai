import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/alerts/alert_models.dart';
import 'package:slash/ops/audit.dart';
import 'package:slash/ops/handoff.dart';

Incident _inc(String id, DateTime fired, [Duration? lasted]) => Incident(
  id: id,
  ruleId: 'r$id',
  serverId: 's1',
  serverName: 'api-1',
  severity: Severity.critical,
  title: 'down $id',
  firedAt: fired,
  resolvedAt: lasted == null ? null : fired.add(lasted),
);

AuditEntry _cmd(String c, DateTime at, {int exit = 0}) =>
    AuditEntry(at: at, serverId: 's1', serverName: 'api-1', source: AuditSource.agent, command: c, exitCode: exit);

void main() {
  final now = DateTime(2026, 12, 10, 20);
  final since = now.subtract(const Duration(hours: 12));

  test('shift stats: median time to resolve and only mutating commands as changes', () {
    final s = shiftStats(
      incidents: [
        _inc('1', now.subtract(const Duration(hours: 3)), const Duration(minutes: 10)),
        _inc('2', now.subtract(const Duration(hours: 2)), const Duration(minutes: 30)),
        _inc('3', now.subtract(const Duration(hours: 1))),
        _inc('old', now.subtract(const Duration(days: 3)), const Duration(minutes: 5)),
      ],
      audit: [
        _cmd('systemctl restart nginx', now.subtract(const Duration(minutes: 20))),
        _cmd('tail -n 50 /var/log/syslog', now.subtract(const Duration(minutes: 25))),
        _cmd('rm -rf /tmp/cache', now.subtract(const Duration(minutes: 30)), exit: 1),
        _cmd('systemctl restart redis', now.subtract(const Duration(days: 2))),
      ],
      since: since,
      now: now,
    );
    expect(s.opened.length, 3);
    expect(s.resolved.length, 2);
    expect(s.open.single.id, '3');
    expect(s.mttr, const Duration(minutes: 20));
    expect(s.longest!.id, '2');
    expect(s.commands, 3);
    expect(s.failed, 1);
    expect(s.changes.map((e) => e.command), ['systemctl restart nginx', 'rm -rf /tmp/cache']);
  });

  test('report calls out open, unacknowledged incidents', () {
    final s = shiftStats(
      incidents: [_inc('3', now.subtract(const Duration(hours: 1)))],
      audit: const [],
      since: since,
      now: now,
    );
    final md = shiftReport(stats: s, uptime: const {}, nameOf: (k) => k, since: since, now: now);
    expect(md, contains('1 still open'));
    expect(md, contains('not acknowledged'));
    expect(md, contains('Nothing changed on servers'));
  });

  test('comment-only checks are not changes, and repeats read once', () {
    final s = shiftStats(
      incidents: const [],
      audit: [
        _cmd('# security check (read-only)', now.subtract(const Duration(minutes: 5))),
        _cmd('docker restart api', now.subtract(const Duration(minutes: 10))),
        _cmd('docker restart api', now.subtract(const Duration(minutes: 20)), exit: 1),
        _cmd('docker restart api', now.subtract(const Duration(minutes: 30))),
      ],
      since: since,
      now: now,
    );
    expect(s.commands, 4);
    expect(s.changes, hasLength(3));
    final md = shiftReport(stats: s, uptime: const {}, nameOf: (k) => k, since: since, now: now);
    expect(md, isNot(contains('security check')));
    expect('docker restart api'.allMatches(md), hasLength(1));
    expect(md, contains('×3 (1 failed)'));
  });
}
