/// Pure parsers for the server probe script output. Kept free of I/O so they
/// can be unit-tested against captured output.
library;

import 'models.dart';

const sectionMarker = '__slash__ ';

/// Collects everything a dashboard needs in one SSH round trip.
const probeScript = r'''
set +e
s() { printf '\n__slash__ %s\n' "$1"; }
s HOSTNAME; hostname 2>/dev/null || uname -n
s OS; (. /etc/os-release 2>/dev/null && printf '%s\n' "$PRETTY_NAME") || uname -sr
s UPTIME; uptime -p 2>/dev/null || uptime
s CORES; nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1
s LOAD; cat /proc/loadavg 2>/dev/null || echo '0 0 0'
s MEMORY; free -m 2>/dev/null
s DISK; df -Pk / 2>/dev/null
s DOCKER; if command -v docker >/dev/null 2>&1; then echo yes; docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.State}}|{{.Ports}}' 2>/dev/null; else echo no; fi
s SYSTEMD; if command -v systemctl >/dev/null 2>&1; then echo yes; systemctl list-units --type=service --all --no-legend --no-pager --plain 2>/dev/null | awk '$3=="active" || $3=="failed"' | head -n 80; else echo no; fi
s PROCESSES; ps -eo pid,comm,%cpu,%mem --sort=-%cpu 2>/dev/null | head -n 11
''';

/// The cheap part of [probeScript]: reads from /proc and two tiny tools,
/// for the frequent tick between full probes.
const lightProbeScript = r'''
set +e
s() { printf '\n__slash__ %s\n' "$1"; }
s UPTIME; uptime -p 2>/dev/null || uptime
s LOAD; cat /proc/loadavg 2>/dev/null || echo '0 0 0'
s MEMORY; free -m 2>/dev/null
s DISK; df -Pk / 2>/dev/null
''';

Map<String, String> parseSections(String output) {
  final sections = <String, StringBuffer>{};
  String? current;
  for (final line in output.split('\n')) {
    if (line.startsWith(sectionMarker)) {
      current = line.substring(sectionMarker.length).trim();
      sections[current] = StringBuffer();
    } else if (current != null) {
      sections[current]!.writeln(line);
    }
  }
  return sections.map((k, v) => MapEntry(k, v.toString().trim()));
}

List<String> _lines(String? raw) => (raw ?? '')
    .split('\n')
    .map((l) => l.trim())
    .where((l) => l.isNotEmpty)
    .toList();

final _ws = RegExp(r'\s+');

ServerSnapshot parseSnapshot(String output, {DateTime? at}) {
  final s = parseSections(output);

  final load = _lines(s['LOAD']).firstOrNull?.split(_ws) ?? const [];
  double loadAt(int i) => i < load.length ? double.tryParse(load[i]) ?? 0 : 0;

  var memUsed = 0;
  var memTotal = 0;
  for (final line in _lines(s['MEMORY'])) {
    if (!line.startsWith('Mem:')) continue;
    final parts = line.split(_ws);
    memTotal = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
    memUsed = parts.length > 2 ? int.tryParse(parts[2]) ?? 0 : 0;
  }

  var diskUsed = 0;
  var diskTotal = 0;
  var diskPct = 0.0;
  final disk = _lines(s['DISK']);
  if (disk.length >= 2) {
    final parts = disk[1].split(_ws);
    if (parts.length >= 5) {
      diskTotal = int.tryParse(parts[1]) ?? 0;
      diskUsed = int.tryParse(parts[2]) ?? 0;
      diskPct = double.tryParse(parts[4].replaceAll('%', '')) ??
          (diskTotal == 0 ? 0 : diskUsed / diskTotal * 100);
    }
  }

  final docker = _lines(s['DOCKER']);
  final hasDocker = docker.firstOrNull == 'yes';
  final systemd = _lines(s['SYSTEMD']);
  final hasSystemd = systemd.firstOrNull == 'yes';

  return ServerSnapshot(
    at: at ?? DateTime.now(),
    hostname: _lines(s['HOSTNAME']).firstOrNull ?? 'server',
    os: _lines(s['OS']).firstOrNull ?? 'Linux',
    uptime: (_lines(s['UPTIME']).firstOrNull ?? '').replaceFirst(RegExp(r'^up\s+'), ''),
    cores: int.tryParse(_lines(s['CORES']).firstOrNull ?? '') ?? 1,
    load1: loadAt(0),
    load5: loadAt(1),
    load15: loadAt(2),
    memUsedMb: memUsed,
    memTotalMb: memTotal,
    diskUsedKb: diskUsed,
    diskTotalKb: diskTotal,
    diskPercent: diskPct.clamp(0, 100),
    hasDocker: hasDocker,
    hasSystemd: hasSystemd,
    containers: hasDocker ? parseContainers(docker.skip(1)) : const [],
    services: hasSystemd ? parseServices(systemd.skip(1)) : const [],
    processes: parseProcesses(_lines(s['PROCESSES'])),
  );
}

List<ContainerInfo> parseContainers(Iterable<String> lines) => [
  for (final line in lines)
    if (line.contains('|'))
      () {
        final p = line.split('|');
        String at(int i) => i < p.length ? p[i] : '';
        return ContainerInfo(
          id: at(0),
          name: at(1),
          image: at(2),
          status: at(3),
          state: at(4).isEmpty ? (at(3).startsWith('Up') ? 'running' : 'exited') : at(4),
          ports: at(5),
        );
      }(),
];

/// `systemctl list-units --plain` rows: UNIT LOAD ACTIVE SUB DESCRIPTION…
List<ServiceInfo> parseServices(Iterable<String> lines) => [
  for (final line in lines)
    if (line.split(_ws).length >= 4)
      () {
        final p = line.split(_ws);
        return ServiceInfo(
          name: p[0].replaceFirst(RegExp(r'\.service$'), ''),
          active: p[2],
          sub: p[3],
          description: p.length > 4 ? p.sublist(4).join(' ') : '',
        );
      }(),
]..sort((a, b) {
  if (a.isFailed != b.isFailed) return a.isFailed ? -1 : 1;
  return a.name.compareTo(b.name);
});

List<ProcessInfo> parseProcesses(List<String> lines) => [
  for (final line in lines.skip(1))
    if (line.split(_ws).length >= 4)
      () {
        final p = line.split(_ws);
        return ProcessInfo(
          pid: int.tryParse(p[0]) ?? 0,
          command: p[1],
          cpu: double.tryParse(p[2]) ?? 0,
          memory: double.tryParse(p[3]) ?? 0,
        );
      }(),
];

/// Single-quotes [value] for POSIX shells.
String shellQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";

/// Container / unit names we are willing to splice into commands.
final safeName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.@:-]*$');
