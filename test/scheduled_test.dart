import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/scheduled.dart';

void main() {
  test('describeCron covers the common shapes', () {
    expect(describeCron('*/5 * * * *'), 'every 5 minutes');
    expect(describeCron('* * * * *'), 'every minute');
    expect(describeCron('15 * * * *'), 'hourly at :15');
    expect(describeCron('0 */6 * * *'), 'every 6 hours at :00');
    expect(describeCron('30 2 * * *'), 'daily at 02:30');
    expect(describeCron('30 2 * * 0'), 'Sun at 02:30');
    expect(describeCron('0 9 * * 1-5'), 'weekdays at 09:00');
    expect(describeCron('0 3 1 * *'), 'monthly on the 1st at 03:00');
    expect(describeCron('@reboot'), 'at boot');
    expect(describeCron('5 4 * 2 3'), '5 4 * 2 3');
  });

  test('parses crontabs, cron.d and timers, failures first', () {
    final jobs = parseScheduled('''
@@crontab deploy
MAILTO=ops@example.com
# backups
30 2 * * * /opt/backup.sh >> /var/log/backup.log 2>&1
@reboot /opt/start.sh
@@crontab root
@@system /etc/cron.d/certbot
SHELL=/bin/sh
0 */12 * * * root test -x /usr/bin/certbot && certbot -q renew
@@timer logrotate.timer
Description=Daily rotation of log files
TimersCalendar={ OnCalendar=*-*-* 00:00:00 ; next_elapse=Fri 2026-12-11 00:00:00 UTC }
TimersMonotonic=
LastTriggerUSec=Thu 2026-12-10 00:00:01 UTC
NextElapseUSecRealtime=Fri 2026-12-11 00:00:00 UTC
Unit=logrotate.service
Result=exit-code
ExecMainStatus=1
ActiveState=failed
@@timer fstrim.timer
Description=Discard unused blocks
TimersCalendar={ OnCalendar=weekly ; next_elapse=n/a }
LastTriggerUSec=n/a
NextElapseUSecRealtime=Mon 2026-12-14 00:00:00 UTC
Unit=fstrim.service
Result=success
ExecMainStatus=0
''');
    expect(jobs.length, 5);
    expect(jobs.first.command, startsWith('logrotate.service'));
    expect(jobs.first.failed, isTrue);
    expect(jobs.first.status, 'exit-code (exit 1)');
    final backup = jobs.firstWhere((j) => j.command.startsWith('/opt/backup.sh'));
    expect(backup.schedule, '30 2 * * *');
    expect(backup.user, 'deploy');
    final certbot = jobs.firstWhere((j) => j.source == '/etc/cron.d/certbot');
    expect(certbot.user, 'root');
    expect(certbot.command, startsWith('test -x'));
    final fstrim = jobs.firstWhere((j) => j.command.startsWith('fstrim'));
    expect(fstrim.schedule, 'weekly');
    expect(fstrim.last, isNull);
    expect(fstrim.failed, isFalse);
  });
}
