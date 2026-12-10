/// What fills a server's disk, and what can be reclaimed safely.
library;

class DiskMount {
  const DiskMount(this.mount, this.size, this.used, this.inodePct);

  final String mount;
  final int size;
  final int used;

  /// Inode use, which fills up separately (many tiny files).
  final int? inodePct;

  double get pct => size == 0 ? 0 : used / size;
}

class DiskHog {
  const DiskHog(this.path, this.bytes);

  final String path;
  final int bytes;
}

/// Something that can be cleaned, with the command and how risky it is.
class Reclaimable {
  const Reclaimable(this.title, this.bytes, this.command, {this.note = '', this.safe = true});

  final String title;
  final int bytes;
  final String command;
  final String note;

  /// Safe = only caches, rotated logs or unused artifacts.
  final bool safe;
}

class DiskReport {
  const DiskReport({
    required this.mounts,
    required this.dirs,
    required this.files,
    required this.reclaim,
    this.deletedOpen = 0,
  });

  final List<DiskMount> mounts;

  /// Biggest directories, largest first.
  final List<DiskHog> dirs;

  /// Biggest single files.
  final List<DiskHog> files;
  final List<Reclaimable> reclaim;

  /// Bytes held by deleted files still open by a process (df counts them, du does not).
  final int deletedOpen;

  int get reclaimableSafe => reclaim.where((r) => r.safe).fold(0, (a, r) => a + r.bytes);
}

/// Sizes in bytes. Read-only; sudo -n where available so du sees everything.
const diskScript = r'''
S() { sudo -n "$@" 2>/dev/null || "$@" 2>/dev/null; }
echo @@df; df -PB1 -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null | tail -n +2
echo @@inodes; df -Pi -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null | tail -n +2
echo @@dirs; S du -xB1 -d 3 / 2>/dev/null | sort -rn | head -40
echo @@files; S find / -xdev -type f -size +200M -printf '%s %p\n' 2>/dev/null | sort -rn | head -15
echo @@journal; S journalctl --disk-usage 2>/dev/null
echo @@aptcache; S du -sB1 /var/cache/apt/archives 2>/dev/null
echo @@rotated; S find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}'
echo @@tmp; S find /tmp /var/tmp -xdev -type f -mtime +7 -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}'
echo @@docker; command -v docker >/dev/null 2>&1 && S docker system df --format '{{.Type}}\t{{.Reclaimable}}' 2>/dev/null
echo @@deleted; S lsof -nP +L1 2>/dev/null | awk 'NR>1 && $7 ~ /^[0-9]+$/ {s+=$7} END{print s+0}'
echo @@end
''';

int parseSize(String s) {
  final m = RegExp(r'([\d.]+)\s*([kKMGT]?i?B?)').firstMatch(s.trim());
  if (m == null) return 0;
  final v = double.tryParse(m[1]!) ?? 0;
  final unit = m[2]!.toUpperCase();
  final mult = switch (unit.isEmpty ? '' : unit[0]) {
    'K' => 1024.0,
    'M' => 1024.0 * 1024,
    'G' => 1024.0 * 1024 * 1024,
    'T' => 1024.0 * 1024 * 1024 * 1024,
    _ => 1.0,
  };
  return (v * mult).round();
}

DiskReport parseDisk(String out) {
  final sections = <String, List<String>>{};
  String? cur;
  for (final line in out.split('\n')) {
    if (line.startsWith('@@')) {
      cur = line.substring(2).trim();
      sections[cur] = [];
    } else if (cur != null && line.trim().isNotEmpty) {
      sections[cur]!.add(line.trim());
    }
  }
  List<String> sec(String k) => sections[k] ?? const [];

  final inodes = <String, int>{};
  for (final l in sec('inodes')) {
    final c = l.split(RegExp(r'\s+'));
    if (c.length >= 6) inodes[c.last] = int.tryParse(c[4].replaceAll('%', '')) ?? 0;
  }
  final mounts = <DiskMount>[];
  for (final l in sec('df')) {
    final c = l.split(RegExp(r'\s+'));
    if (c.length < 6) continue;
    final size = int.tryParse(c[1]) ?? 0;
    if (size < 512 * 1024 * 1024) continue; // /boot/efi and friends
    mounts.add(DiskMount(c.last, size, int.tryParse(c[2]) ?? 0, inodes[c.last]));
  }
  mounts.sort((a, b) => b.pct.compareTo(a.pct));

  final dirs = <DiskHog>[];
  for (final l in sec('dirs')) {
    final i = l.indexOf(RegExp(r'\s'));
    if (i < 0) continue;
    final path = l.substring(i).trim();
    if (path == '/') continue;
    dirs.add(DiskHog(path, int.tryParse(l.substring(0, i)) ?? 0));
  }
  // Drop a parent when a child accounts for most of it, so the list points at the real culprit.
  final culprits = <DiskHog>[];
  for (final d in dirs) {
    final child = dirs.where((c) => c.path.startsWith('${d.path}/') && c.bytes >= d.bytes * 0.6).isNotEmpty;
    if (!child) culprits.add(d);
  }

  final files = <DiskHog>[];
  for (final l in sec('files')) {
    final i = l.indexOf(' ');
    if (i > 0) files.add(DiskHog(l.substring(i + 1), int.tryParse(l.substring(0, i)) ?? 0));
  }

  final reclaim = <Reclaimable>[];
  final journal = sec('journal').join(' ');
  final jm = RegExp(r'take up ([\d.]+\s*[KMGT]?i?B?)').firstMatch(journal);
  final jBytes = jm == null ? 0 : parseSize(jm[1]!);
  if (jBytes > 300 * 1024 * 1024) {
    reclaim.add(
      Reclaimable(
        'Systemd journal',
        jBytes - 200 * 1024 * 1024,
        'sudo journalctl --vacuum-size=200M',
        note: 'Keeps the newest 200 MB of logs.',
      ),
    );
  }
  final apt = int.tryParse(sec('aptcache').firstOrNull?.split(RegExp(r'\s+')).first ?? '') ?? 0;
  if (apt > 50 * 1024 * 1024) {
    reclaim.add(
      Reclaimable(
        'APT package cache',
        apt,
        'sudo apt-get clean',
        note: 'Downloaded .deb files; reinstalls fetch them again.',
      ),
    );
  }
  final rotated = int.tryParse(sec('rotated').firstOrNull ?? '') ?? 0;
  if (rotated > 50 * 1024 * 1024) {
    reclaim.add(
      Reclaimable(
        'Rotated logs in /var/log',
        rotated,
        r"sudo find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -delete",
        note: 'Old, already-rotated log files.',
      ),
    );
  }
  final tmp = int.tryParse(sec('tmp').firstOrNull ?? '') ?? 0;
  if (tmp > 50 * 1024 * 1024) {
    reclaim.add(
      Reclaimable('Temp files older than 7 days', tmp, 'sudo find /tmp /var/tmp -xdev -type f -mtime +7 -delete'),
    );
  }
  for (final l in sec('docker')) {
    final c = l.split('\t');
    if (c.length < 2) continue;
    final bytes = parseSize(c[1]);
    if (bytes < 100 * 1024 * 1024) continue;
    switch (c[0]) {
      case 'Images':
        reclaim.add(
          Reclaimable(
            'Unused Docker images',
            bytes,
            'docker image prune -a -f',
            note: 'Images no container uses. They are pulled again when needed.',
          ),
        );
      case 'Build Cache':
        reclaim.add(Reclaimable('Docker build cache', bytes, 'docker builder prune -f'));
      case 'Containers':
        reclaim.add(
          Reclaimable(
            'Stopped containers',
            bytes,
            'docker container prune -f',
            note: 'Their writable layers are lost.',
            safe: false,
          ),
        );
      case 'Local Volumes':
        reclaim.add(
          Reclaimable(
            'Unused Docker volumes',
            bytes,
            'docker volume prune -f',
            note: 'Volumes hold data. Check before deleting.',
            safe: false,
          ),
        );
    }
  }
  reclaim.sort((a, b) => b.bytes.compareTo(a.bytes));
  final deleted = int.tryParse(sec('deleted').lastOrNull ?? '') ?? 0;
  if (deleted > 100 * 1024 * 1024) {
    reclaim.add(
      Reclaimable(
        'Deleted files still held open',
        deleted,
        'sudo lsof -nP +L1',
        note: 'A process keeps them alive. Restart it (often a log writer) to free the space.',
        safe: false,
      ),
    );
  }
  return DiskReport(
    mounts: mounts,
    dirs: culprits.take(12).toList(),
    files: files,
    reclaim: reclaim,
    deletedOpen: deleted,
  );
}
