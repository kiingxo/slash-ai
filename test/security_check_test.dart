import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/security_check.dart';

void main() {
  test('a wide-open box gets the right findings, worst first', () {
    final f = parseSecurity('''
ssh_root=yes
ssh_password=yes
updates=14
security_updates=3
auto_updates=no
reboot=yes
ssh_failures=4210
firewall=none
fail2ban=no
public_ports=22 80 443 6379 2375
uid0=toor
empty_passwords=
keys=2
root_keys=1
''');
    final ids = f.map((x) => x.id).toList();
    expect(ids.first, isIn(['ssh_root', 'updates', 'firewall', 'port_2375', 'uid0']));
    expect(
      ids,
      containsAll([
        'ssh_root',
        'ssh_password',
        'updates',
        'auto_updates',
        'reboot',
        'bruteforce',
        'firewall',
        'port_6379',
        'port_2375',
        'uid0',
      ]),
    );
    expect(f.firstWhere((x) => x.id == 'bruteforce').fix, contains('fail2ban'));
    expect(securityScore(f), 0);
    expect(f.last.posture, isNot(Posture.bad));
  });

  test('a hardened box scores 100', () {
    final f = parseSecurity(
      'ssh_root=prohibit-password\nssh_password=no\nupdates=0\nsecurity_updates=0\nauto_updates=yes\nreboot=no\nssh_failures=0\nfirewall=ufw\nfail2ban=yes\npublic_ports=22 443\nuid0=\nempty_passwords=\n',
    );
    expect(securityScore(f), 100);
    expect(
      f.where((x) => x.posture == Posture.good).map((x) => x.id),
      containsAll(['ssh_root', 'ssh_password', 'updates', 'firewall']),
    );
  });
}
