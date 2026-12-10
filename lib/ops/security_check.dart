/// A read-only security posture check for one Linux server.
library;

enum Posture { good, warn, bad, info }

class SecurityFinding {
  const SecurityFinding(this.id, this.posture, this.title, this.detail, {this.fix});

  final String id;
  final Posture posture;
  final String title;
  final String detail;

  /// A command that addresses it, for a human or the agent to review.
  final String? fix;
}

/// Prints `key=value` lines. Read-only; uses sudo -n only where it helps and
/// never prompts.
const securityScript = r'''
S() { sudo -n "$@" 2>/dev/null || "$@" 2>/dev/null; }
cfg=$(S sshd -T 2>/dev/null)
if [ -z "$cfg" ]; then cfg=$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -Ev '^\s*(#|$)' | tr 'A-Z' 'a-z'); fi
echo "ssh_root=$(printf '%s\n' "$cfg" | awk '$1=="permitrootlogin"{print $2; exit}')"
echo "ssh_password=$(printf '%s\n' "$cfg" | awk '$1=="passwordauthentication"{print $2; exit}')"
echo "ssh_port=$(printf '%s\n' "$cfg" | awk '$1=="port"{print $2; exit}')"
if command -v apt-get >/dev/null 2>&1; then
  up=$(apt list --upgradable 2>/dev/null | grep -c upgradable)
  sec=$(apt list --upgradable 2>/dev/null | grep -ci -- '-security')
  echo "updates=$up"; echo "security_updates=$sec"
  if [ -f /etc/apt/apt.conf.d/20auto-upgrades ] && grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then echo auto_updates=yes; else echo auto_updates=no; fi
elif command -v dnf >/dev/null 2>&1; then
  echo "updates=$(dnf -q check-update 2>/dev/null | grep -c '^[a-zA-Z0-9]')"
  echo "security_updates=$(dnf -q updateinfo list --security 2>/dev/null | wc -l)"
  if systemctl is-enabled dnf-automatic.timer >/dev/null 2>&1; then echo auto_updates=yes; else echo auto_updates=no; fi
fi
[ -f /var/run/reboot-required ] && echo reboot=yes || echo reboot=no
fails=$(S journalctl -q --since "-24h" -u ssh -u sshd 2>/dev/null | grep -cE 'Failed password|Invalid user')
[ "$fails" = 0 ] && fails=$(S grep -hcE 'Failed password|Invalid user' /var/log/auth.log /var/log/secure 2>/dev/null | awk '{s+=$1} END{print s+0}')
echo "ssh_failures=$fails"
if command -v ufw >/dev/null 2>&1 && S ufw status | grep -q 'Status: active'; then echo firewall=ufw
elif command -v firewall-cmd >/dev/null 2>&1 && S firewall-cmd --state 2>/dev/null | grep -q running; then echo firewall=firewalld
elif [ "$(S nft list ruleset 2>/dev/null | grep -c 'drop\|reject')" -gt 0 ]; then echo firewall=nftables
elif [ "$(S iptables -S 2>/dev/null | grep -cE '^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)')" -gt 0 ]; then echo firewall=iptables
else echo firewall=none; fi
systemctl is-active fail2ban >/dev/null 2>&1 && echo fail2ban=yes || echo fail2ban=no
echo "public_ports=$(ss -ltnH 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|::1)' | sed 's/.*://' | sort -un | tr '\n' ' ')"
echo "uid0=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | tr '\n' ' ')"
echo "empty_passwords=$(S awk -F: '$2=="" {print $1}' /etc/shadow | tr '\n' ' ')"
echo "keys=$(cat ~/.ssh/authorized_keys 2>/dev/null | grep -c '^[a-z]')"
echo "root_keys=$(S cat /root/.ssh/authorized_keys | grep -c '^[a-z]')"
''';

List<SecurityFinding> parseSecurity(String output) {
  final v = <String, String>{};
  for (final line in output.split('\n')) {
    final i = line.indexOf('=');
    if (i > 0) v[line.substring(0, i).trim()] = line.substring(i + 1).trim();
  }
  int? n(String k) => int.tryParse(v[k] ?? '');
  final f = <SecurityFinding>[];

  final root = v['ssh_root'] ?? '';
  if (root == 'yes') {
    f.add(
      const SecurityFinding(
        'ssh_root',
        Posture.bad,
        'Root can log in with a password over SSH',
        'PermitRootLogin is yes.',
        fix: "sudo sed -i 's/^#\\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config && sudo systemctl reload ssh || sudo systemctl reload sshd",
      ),
    );
  } else if (root.isNotEmpty) {
    f.add(SecurityFinding('ssh_root', Posture.good, 'Root password login is off', 'PermitRootLogin is $root.'));
  }
  final pw = v['ssh_password'] ?? '';
  if (pw == 'yes') {
    f.add(
      const SecurityFinding(
        'ssh_password',
        Posture.warn,
        'SSH accepts passwords',
        'Keys only stops password guessing entirely. Make sure your key works first.',
        fix: "sudo sed -i 's/^#\\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config && sudo systemctl reload ssh || sudo systemctl reload sshd",
      ),
    );
  } else if (pw == 'no') {
    f.add(const SecurityFinding('ssh_password', Posture.good, 'SSH is key-only', 'PasswordAuthentication is no.'));
  }

  final sec = n('security_updates');
  final up = n('updates');
  if (sec != null && sec > 0) {
    f.add(
      SecurityFinding(
        'updates',
        Posture.bad,
        '$sec security update${sec == 1 ? '' : 's'} pending',
        '${up ?? sec} packages can be upgraded in total.',
        fix: 'sudo apt-get update && sudo apt-get -y upgrade',
      ),
    );
  } else if (up != null && up > 0) {
    f.add(
      SecurityFinding(
        'updates',
        Posture.info,
        '$up package update${up == 1 ? '' : 's'} available',
        'None are flagged as security fixes.',
      ),
    );
  } else if (up != null) {
    f.add(const SecurityFinding('updates', Posture.good, 'Packages are up to date', ''));
  }
  if (v['auto_updates'] == 'no') {
    f.add(
      const SecurityFinding(
        'auto_updates',
        Posture.warn,
        'Automatic security updates are off',
        'unattended-upgrades (or dnf-automatic) is not enabled.',
        fix: 'sudo apt-get install -y unattended-upgrades && sudo dpkg-reconfigure -f noninteractive unattended-upgrades',
      ),
    );
  }
  if (v['reboot'] == 'yes') {
    f.add(
      const SecurityFinding(
        'reboot',
        Posture.warn,
        'Reboot required',
        'An updated kernel or library is installed but not running yet.',
      ),
    );
  }

  final fails = n('ssh_failures') ?? 0;
  final f2b = v['fail2ban'] == 'yes';
  if (fails >= 100) {
    f.add(
      SecurityFinding(
        'bruteforce',
        f2b ? Posture.info : Posture.warn,
        '$fails failed SSH logins in 24h',
        f2b ? 'fail2ban is banning repeat offenders.' : 'Someone is guessing passwords and nothing is banning them.',
        fix: f2b ? null : 'sudo apt-get install -y fail2ban && sudo systemctl enable --now fail2ban',
      ),
    );
  } else if (fails > 0) {
    f.add(
      SecurityFinding(
        'bruteforce',
        Posture.info,
        '$fails failed SSH login${fails == 1 ? '' : 's'} in 24h',
        f2b ? 'fail2ban is active.' : '',
      ),
    );
  }

  final fw = v['firewall'] ?? '';
  if (fw == 'none') {
    f.add(
      const SecurityFinding(
        'firewall',
        Posture.bad,
        'No firewall is filtering traffic',
        'Every listening port is reachable unless your provider filters it upstream.',
        fix: 'sudo ufw allow OpenSSH && sudo ufw --force enable',
      ),
    );
  } else if (fw.isNotEmpty) {
    f.add(SecurityFinding('firewall', Posture.good, 'Firewall active ($fw)', ''));
  }

  const risky = {
    2375: 'Docker API without TLS',
    6379: 'Redis',
    27017: 'MongoDB',
    9200: 'Elasticsearch',
    5432: 'PostgreSQL',
    3306: 'MySQL',
    11211: 'Memcached',
    5984: 'CouchDB',
    8086: 'InfluxDB',
  };
  final ports = (v['public_ports'] ?? '').split(RegExp(r'\s+')).map(int.tryParse).nonNulls.toSet();
  for (final p in ports.where(risky.containsKey)) {
    f.add(
      SecurityFinding(
        'port_$p',
        p == 2375 ? Posture.bad : Posture.warn,
        '${risky[p]} listens on all interfaces (:$p)',
        fw == 'none'
            ? 'With no firewall this is reachable from the internet.'
            : 'Check the firewall really blocks it, or bind it to 127.0.0.1.',
      ),
    );
  }
  if (ports.isNotEmpty) {
    f.add(
      SecurityFinding(
        'ports',
        Posture.info,
        '${ports.length} port${ports.length == 1 ? '' : 's'} open beyond localhost',
        (ports.toList()..sort()).join(', '),
      ),
    );
  }

  final uid0 = (v['uid0'] ?? '').trim();
  if (uid0.isNotEmpty) {
    f.add(SecurityFinding('uid0', Posture.bad, 'Extra root accounts: $uid0', 'Accounts other than root have UID 0.'));
  }
  final empty = (v['empty_passwords'] ?? '').trim();
  if (empty.isNotEmpty) {
    f.add(
      SecurityFinding(
        'empty_pw',
        Posture.bad,
        'Accounts with no password: $empty',
        '',
        fix: 'sudo passwd -l ${empty.split(' ').first}',
      ),
    );
  }
  final keys = n('keys'), rootKeys = n('root_keys');
  if (keys != null || rootKeys != null) {
    f.add(
      SecurityFinding(
        'keys',
        Posture.info,
        'Authorized SSH keys',
        'This user: ${keys ?? '?'} · root: ${rootKeys ?? '?'}. Remove any you do not recognise.',
      ),
    );
  }

  f.sort((a, b) => _rank(a.posture).compareTo(_rank(b.posture)));
  return f;
}

int _rank(Posture p) => switch (p) {
  Posture.bad => 0,
  Posture.warn => 1,
  Posture.info => 2,
  Posture.good => 3,
};

/// 0–100: starts at 100, bad findings cost 25, warnings 10.
int securityScore(List<SecurityFinding> f) =>
    (100 - f.where((x) => x.posture == Posture.bad).length * 25 - f.where((x) => x.posture == Posture.warn).length * 10)
        .clamp(0, 100);
