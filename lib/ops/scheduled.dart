/// Cron jobs and systemd timers on a server.
library;

class ScheduledJob {
  const ScheduledJob({
    required this.source,
    required this.schedule,
    required this.command,
    this.user,
    this.last,
    this.next,
    this.failed = false,
    this.status,
  });

  /// `timer`, `crontab (root)`, `/etc/cron.d/backup`…
  final String source;

  /// Cron expression or systemd calendar spec.
  final String schedule;
  final String command;
  final String? user;
  final String? last;
  final String? next;
  final bool failed;
  final String? status;

  bool get isTimer => source == 'timer';
}

const scheduledScript = r'''
S() { sudo -n "$@" 2>/dev/null || "$@" 2>/dev/null; }
echo "@@crontab $(id -un)"; crontab -l 2>/dev/null
echo "@@crontab root"; sudo -n crontab -l -u root 2>/dev/null
echo "@@system /etc/crontab"; cat /etc/crontab 2>/dev/null
for f in /etc/cron.d/*; do [ -f "$f" ] && { echo "@@system $f"; cat "$f"; }; done
if command -v systemctl >/dev/null 2>&1; then
  for t in $(systemctl list-units --type=timer --all --no-legend --plain 2>/dev/null | awk '{print $1}'); do
    echo "@@timer $t"
    systemctl show "$t" -p Description -p TimersCalendar -p TimersMonotonic -p LastTriggerUSec -p NextElapseUSecRealtime -p Unit 2>/dev/null
    u=$(systemctl show "$t" -p Unit --value 2>/dev/null)
    [ -n "$u" ] && systemctl show "$u" -p Result -p ExecMainStatus -p ActiveState 2>/dev/null
  done
fi
''';

List<ScheduledJob> parseScheduled(String out) {
  final jobs = <ScheduledJob>[];
  String? kind;
  String? arg;
  final props = <String, String>{};

  void flushTimer() {
    if (kind != 'timer' || arg == null) return;
    final cal = props['TimersCalendar'] ?? '';
    final spec = RegExp(r'OnCalendar=([^;]+)').firstMatch(cal)?.group(1)?.trim();
    final mono = RegExp(r'(OnUnitActiveUSec|OnBootUSec|OnActiveUSec)=([^;]+)')
        .firstMatch(props['TimersMonotonic'] ?? '');
    final result = props['Result'] ?? '';
    final code = props['ExecMainStatus'] ?? '0';
    String? clean(String? v) => v == null || v.isEmpty || v == 'n/a' || v == '0' ? null : v;
    jobs.add(
      ScheduledJob(
        source: 'timer',
        schedule: spec ?? (mono == null ? '?' : 'every ${mono.group(2)!.trim()}'),
        command: '${props['Unit'] ?? arg}${(props['Description'] ?? '').isEmpty ? '' : ' — ${props['Description']}'}',
        last: clean(props['LastTriggerUSec']),
        next: clean(props['NextElapseUSecRealtime']),
        failed: (result.isNotEmpty && result != 'success') || (code != '0' && code.isNotEmpty),
        status: result.isEmpty ? null : (code == '0' ? result : '$result (exit $code)'),
      ),
    );
    props.clear();
  }

  for (final raw in out.split('\n')) {
    final line = raw.trimRight();
    if (line.startsWith('@@')) {
      flushTimer();
      final sp = line.indexOf(' ');
      kind = sp < 0 ? line.substring(2) : line.substring(2, sp);
      arg = sp < 0 ? null : line.substring(sp + 1).trim();
      continue;
    }
    if (kind == 'timer') {
      final i = line.indexOf('=');
      if (i > 0) props[line.substring(0, i)] = line.substring(i + 1);
      continue;
    }
    final t = line.trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    if (RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=').hasMatch(t)) continue; // SHELL=, PATH=, MAILTO=
    final system = kind == 'system';
    final parts = t.split(RegExp(r'\s+'));
    if (parts.first.startsWith('@')) {
      final skip = system ? 2 : 1;
      if (parts.length <= skip) continue;
      jobs.add(
        ScheduledJob(
          source: system ? arg! : 'crontab ($arg)',
          schedule: parts.first,
          user: system ? parts[1] : arg,
          command: parts.skip(skip).join(' '),
        ),
      );
      continue;
    }
    final need = system ? 7 : 6;
    if (parts.length < need) continue;
    jobs.add(
      ScheduledJob(
        source: system ? arg! : 'crontab ($arg)',
        schedule: parts.take(5).join(' '),
        user: system ? parts[5] : arg,
        command: parts.skip(need - 1).join(' '),
      ),
    );
  }
  flushTimer();
  // Debian's /etc/crontab runs cron.hourly/daily/… via run-parts; keep it but it's noise first.
  jobs.sort((a, b) => (b.failed ? 1 : 0).compareTo(a.failed ? 1 : 0));
  return jobs;
}

/// "*/5 * * * *" → "every 5 minutes", "30 2 * * 0" → "Sun at 02:30".
String describeCron(String expr) {
  switch (expr) {
    case '@reboot':
      return 'at boot';
    case '@hourly':
      return 'hourly';
    case '@daily' || '@midnight':
      return 'daily at 00:00';
    case '@weekly':
      return 'weekly (Sun 00:00)';
    case '@monthly':
      return 'monthly (1st, 00:00)';
    case '@yearly' || '@annually':
      return 'yearly (1 Jan)';
  }
  final f = expr.split(' ');
  if (f.length != 5) return expr;
  final [min, hour, dom, mon, dow] = f;
  const days = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  String two(String v) => v.padLeft(2, '0');
  final step = RegExp(r'^\*/(\d+)$');
  bool num(String v) => RegExp(r'^\d+$').hasMatch(v);
  final rest = dom == '*' && mon == '*' && dow == '*';

  if (rest && hour == '*') {
    if (min == '*') return 'every minute';
    final s = step.firstMatch(min);
    if (s != null) return 'every ${s[1]} minutes';
    if (num(min)) return 'hourly at :${two(min)}';
  }
  if (rest && num(min)) {
    final s = step.firstMatch(hour);
    if (s != null) return 'every ${s[1]} hours at :${two(min)}';
  }
  if (num(min) && num(hour)) {
    final at = '${two(hour)}:${two(min)}';
    if (rest) return 'daily at $at';
    if (dom == '*' && mon == '*') {
      if (num(dow)) return '${days[int.parse(dow) % 8]} at $at';
      if (dow == '1-5') return 'weekdays at $at';
      if (dow == '0,6' || dow == '6,0') return 'weekends at $at';
    }
    if (num(dom) && mon == '*' && dow == '*') return 'monthly on the $dom${_ordinal(int.parse(dom))} at $at';
  }
  return expr;
}

String _ordinal(int n) {
  if (n % 100 >= 11 && n % 100 <= 13) return 'th';
  return switch (n % 10) {
    1 => 'st',
    2 => 'nd',
    3 => 'rd',
    _ => 'th',
  };
}
