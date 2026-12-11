/// Decides which shell commands an agent may run without asking.
library;

enum CommandClass {
  /// Only reads state. Safe to auto-run under the default policy.
  readOnly,

  /// Changes state (writes files, restarts services, installs packages).
  mutating,

  /// Hard or impossible to undo (deletes data, reboots, wipes disks).
  destructive,
}

/// How much a user trusts the agent on one environment.
enum ExecPolicy {
  /// Every command needs approval.
  askAll('Ask every time', 'Every command waits for your OK.'),

  /// Read-only commands run immediately; anything else asks.
  autoReadOnly('Auto-run reads', 'Diagnostics run immediately. Changes wait for your OK.'),

  /// Everything but destructive commands runs immediately.
  trusted('Trusted', 'Only destructive commands wait for your OK.');

  const ExecPolicy(this.label, this.blurb);

  final String label;
  final String blurb;

  bool needsApproval(CommandClass c) => switch (this) {
    ExecPolicy.askAll => true,
    ExecPolicy.autoReadOnly => c != CommandClass.readOnly,
    ExecPolicy.trusted => c == CommandClass.destructive,
  };

  static ExecPolicy parse(String? name) =>
      ExecPolicy.values.firstWhere((p) => p.name == name, orElse: () => ExecPolicy.autoReadOnly);
}

const _readOnly = {
  'ls', 'cat', 'head', 'tail', 'less', 'grep', 'egrep', 'fgrep', 'rg', 'ag', 'find', 'fd', 'tree', 'wc', 'stat', 'file',
  'du', 'df', 'free', 'uptime', 'uname', 'hostname', 'hostnamectl', 'whoami', 'id', 'groups', 'w', 'who', 'last',
  'ps', 'pgrep', 'pidof', 'top', 'htop', 'vmstat', 'iostat', 'mpstat', 'lscpu', 'lsblk', 'lsof', 'lsmod', 'nproc',
  'ss', 'netstat', 'ip', 'ifconfig', 'ping', 'dig', 'nslookup', 'host', 'traceroute', 'tracepath',
  'journalctl', 'dmesg', 'date', 'cal', 'timedatectl', 'echo', 'printf', 'pwd', 'which', 'whereis', 'type',
  'sort', 'uniq', 'cut', 'tr', 'awk', 'jq', 'yq', 'column', 'diff', 'cmp', 'md5sum', 'sha256sum', 'base64',
  'basename', 'dirname', 'realpath', 'readlink', 'test', '[', 'true', 'false', 'seq', 'sleep', 'getent',
  'nginx', 'apachectl', 'openssl', 'curl', 'wget', 'nc', 'crontab', 'ufw', 'iptables', 'help', 'man',
  'node', 'python', 'python3', 'php', 'ruby', 'go', 'java', 'dotnet', 'psql', 'mysql', 'redis-cli', 'pm2',
  'git', 'docker', 'podman', 'kubectl', 'systemctl', 'service', 'npm', 'yarn', 'pnpm', 'apt', 'apt-cache',
  'dpkg', 'rpm', 'snap', 'certbot', 'tee', 'sed', 'xargs', 'env', 'printenv', 'zcat', 'zgrep', 'tar', 'unzip',
};

/// Sub-commands that are read-only for tools that can also change state.
const _readOnlySub = <String, Set<String>>{
  'git': {'status', 'log', 'diff', 'show', 'branch', 'remote', 'rev-parse', 'ls-files', 'blame', 'describe', 'tag', 'shortlog', 'reflog', 'config'},
  'docker': {'ps', 'logs', 'inspect', 'images', 'stats', 'top', 'port', 'version', 'info', 'events', 'df', 'history', 'network', 'volume', 'compose'},
  'podman': {'ps', 'logs', 'inspect', 'images', 'stats', 'top', 'port', 'version', 'info'},
  'kubectl': {'get', 'describe', 'logs', 'top', 'explain', 'version', 'config', 'api-resources', 'events'},
  'systemctl': {'status', 'is-active', 'is-enabled', 'is-failed', 'list-units', 'list-unit-files', 'list-timers', 'show', 'cat'},
  'service': {'--status-all'},
  'npm': {'ls', 'list', 'view', 'outdated', 'audit', '--version', '-v'},
  'yarn': {'list', 'info', 'why', '--version'},
  'pnpm': {'ls', 'list', 'why', 'outdated', '--version'},
  'apt': {'list', 'show', 'search', 'policy'},
  'apt-cache': {'show', 'search', 'policy', 'depends'},
  'dpkg': {'-l', '-L', '-s', '--list', '--status'},
  'rpm': {'-q', '-qa', '-qi', '-ql'},
  'snap': {'list', 'info'},
  'certbot': {'certificates'},
  'pm2': {'ls', 'list', 'status', 'logs', 'show', 'describe', 'monit'},
  'nginx': {'-t', '-T', '-v', '-V'},
  'crontab': {'-l'},
  'ufw': {'status'},
  'iptables': {'-L', '-S', '--list'},
  'ip': {'a', 'addr', 'r', 'route', 'link', 'neigh', '-br', '-s', '-4', '-6'},
  'tar': {'-t', '-tf', '-tzf', '-tvf', '-tvzf', 'tf', 'tzf', 'tvf'},
  'unzip': {'-l'},
  'openssl': {'x509', 's_client', 'version', 'req', 'verify'},
  'redis-cli': {'info', 'ping', 'get', 'keys', 'scan', 'ttl', 'type', 'dbsize'},
};

/// Interpreters and tools whose read-only-ness depends on arguments we
/// can't judge: only version/help flags count as reads.
const _argSensitive = {'node', 'python', 'python3', 'php', 'ruby', 'go', 'java', 'dotnet', 'psql', 'mysql'};

final _destructive = <RegExp>[
  RegExp(r'\brm\s+(-[a-zA-Z]*[rf][a-zA-Z]*\s+)+'),
  RegExp(r'\b(mkfs(\.\w+)?|fdisk|parted|wipefs|shred)\b'),
  RegExp(r'\bdd\s+.*\bof='),
  RegExp(r'\b(reboot|shutdown|poweroff|halt)\b'),
  RegExp(r'\binit\s+[06]\b'),
  RegExp(r'\b(drop\s+(database|table|schema)|truncate\s+table)\b', caseSensitive: false),
  RegExp(r'\bdocker\s+(system|volume|image|container|network)\s+prune\b'),
  RegExp(r'\bdocker\s+(rm|rmi)\b'),
  RegExp(r'\bdocker\s+compose\s+down\b.*(-v|--volumes)'),
  RegExp(r'\bkubectl\s+delete\b'),
  RegExp(r'\bgit\s+(push\s+.*(--force|-f\b)|reset\s+--hard|clean\s+-[a-z]*f)'),
  RegExp(r'\b(userdel|deluser|groupdel)\b'),
  RegExp(r'\bchmod\s+(-R\s+)?[0-7]*777\s+/'),
  RegExp(r'>\s*/dev/sd[a-z]'),
  RegExp(r'\bcrontab\s+-r\b'),
  RegExp(r'\biptables\s+-F\b'),
  RegExp(r'\bufw\s+(disable|reset)\b'),
  RegExp(r':\(\)\s*\{'),
];

/// Splits on unquoted `;`, `&&`, `||`, `|` and newlines.
List<String> _segments(String command) {
  final out = <String>[];
  final b = StringBuffer();
  String? quote;
  for (var i = 0; i < command.length; i++) {
    final c = command[i];
    if (quote != null) {
      b.write(c);
      if (c == quote) quote = null;
      continue;
    }
    if (c == "'" || c == '"') {
      quote = c;
      b.write(c);
    } else if (c == ';' || c == '\n' || c == '|' || (c == '&' && i + 1 < command.length && command[i + 1] == '&')) {
      out.add(b.toString());
      b.clear();
      if (c == '&' || (c == '|' && i + 1 < command.length && command[i + 1] == '|')) i++;
    } else {
      b.write(c);
    }
  }
  out.add(b.toString());
  return out.map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
}

bool _hasWriteRedirect(String segment) {
  String? quote;
  for (var i = 0; i < segment.length; i++) {
    final c = segment[i];
    if (quote != null) {
      if (c == quote) quote = null;
      continue;
    }
    if (c == "'" || c == '"') {
      quote = c;
    } else if (c == '>') {
      final rest = segment.substring(i + 1).trimLeft();
      final prev = i > 0 ? segment[i - 1] : ' ';
      if (rest.startsWith('&') || rest.startsWith('/dev/null')) continue;
      if (prev == '2' && rest.startsWith('&1')) continue;
      return true;
    }
  }
  return false;
}

/// Classifies [command] conservatively: anything not clearly a read is a
/// change, and known-dangerous patterns are destructive.
CommandClass classifyCommand(String command) {
  final text = command.trim();
  if (text.isEmpty) return CommandClass.readOnly;
  // Only comments, as in the labels the app records for its own read-only checks.
  if (text.split('\n').every((l) => l.trim().isEmpty || l.trim().startsWith('#'))) return CommandClass.readOnly;
  for (final r in _destructive) {
    if (r.hasMatch(text)) return CommandClass.destructive;
  }
  if (text.contains(r'$(') || text.contains('`')) return CommandClass.mutating;
  for (final seg in _segments(text)) {
    if (_hasWriteRedirect(seg)) return CommandClass.mutating;
    final words = seg.split(RegExp(r'\s+')).where((w) => !RegExp(r'^\w+=').hasMatch(w)).toList();
    if (words.isEmpty) continue;
    var i = 0;
    if (words[i] == 'sudo') {
      i++;
      while (i < words.length && words[i].startsWith('-')) {
        i++;
      }
    }
    if (i >= words.length) return CommandClass.mutating;
    final cmd = words[i].split('/').last;
    final args = words.skip(i + 1).toList();
    if (!_readOnly.contains(cmd)) return CommandClass.mutating;
    if (cmd == 'sed' && args.any((a) => a.startsWith('-i') || a == '--in-place')) return CommandClass.mutating;
    if (cmd == 'tee' && args.any((a) => !a.startsWith('-') && a != '/dev/null')) return CommandClass.mutating;
    if (cmd == 'find' && args.any((a) => a == '-delete' || a == '-exec' || a == '-execdir')) return CommandClass.mutating;
    if (cmd == 'xargs') return CommandClass.mutating;
    if ((cmd == 'curl' || cmd == 'wget') &&
        args.any((a) => a == '-X' || a.startsWith('--request') || a == '-d' || a.startsWith('--data') || a == '-o' || a == '-O' || a == '-T' || a == '--upload-file' || a == '-F')) {
      if (!(cmd == 'wget' && args.contains('-O-'))) return CommandClass.mutating;
    }
    if (cmd == 'wget' && !args.contains('-O-') && !args.contains('--spider') && !args.contains('-qO-')) return CommandClass.mutating;
    if (_argSensitive.contains(cmd) && !args.every((a) => a == '--version' || a == '-v' || a == '-V' || a == 'version')) {
      return CommandClass.mutating;
    }
    final subs = _readOnlySub[cmd];
    if (subs != null) {
      final sub = args.firstWhere((a) => cmd == 'ip' || cmd == 'tar' || cmd == 'dpkg' || cmd == 'rpm' || cmd == 'nginx' || cmd == 'crontab' || cmd == 'iptables' || cmd == 'unzip' || !a.startsWith('-'), orElse: () => '');
      // Bare `systemctl --flags` lists units.
      if (!subs.contains(sub) && !(cmd == 'systemctl' && sub.isEmpty)) return CommandClass.mutating;
      if (cmd == 'docker' && sub == 'compose' && !args.any((a) => const {'ps', 'logs', 'config', 'ls', 'top', 'images'}.contains(a))) {
        return CommandClass.mutating;
      }
      if (cmd == 'git' && sub == 'branch' && args.any((a) => a == '-d' || a == '-D' || a == '-m' || a == '-M')) return CommandClass.mutating;
      if (cmd == 'git' && (sub == 'config' || sub == 'tag' || sub == 'remote') && args.length > 2 && !args.contains('-l') && !args.contains('--list') && !args.contains('-v') && !args.contains('--get')) {
        return CommandClass.mutating;
      }
    }
  }
  return CommandClass.readOnly;
}
