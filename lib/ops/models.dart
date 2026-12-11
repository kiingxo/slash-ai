import 'package:flutter/foundation.dart';

enum SshAuth { password, key }

/// A saved server. Secrets (password / private key) live in the Vault.
@immutable
class ServerProfile {
  const ServerProfile({
    required this.id,
    required this.name,
    required this.host,
    this.port = 22,
    required this.username,
    this.auth = SshAuth.key,
    this.tags = const [],
    this.hostKey,
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final String username;
  final SshAuth auth;
  final List<String> tags;

  /// Trusted host-key fingerprint (hex), pinned on first connect.
  final String? hostKey;

  String get endpoint => '$username@$host${port == 22 ? '' : ':$port'}';

  ServerProfile copyWith({
    String? name,
    String? host,
    int? port,
    String? username,
    SshAuth? auth,
    List<String>? tags,
    String? hostKey,
    bool clearHostKey = false,
  }) => ServerProfile(
    id: id,
    name: name ?? this.name,
    host: host ?? this.host,
    port: port ?? this.port,
    username: username ?? this.username,
    auth: auth ?? this.auth,
    tags: tags ?? this.tags,
    hostKey: clearHostKey ? null : (hostKey ?? this.hostKey),
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    'username': username,
    'auth': auth.name,
    'tags': tags,
    'hostKey': hostKey,
  };

  factory ServerProfile.fromJson(Map<String, Object?> j) => ServerProfile(
    id: '${j['id']}',
    name: '${j['name']}',
    host: '${j['host']}',
    port: (j['port'] as num?)?.toInt() ?? 22,
    username: '${j['username']}',
    auth: SshAuth.values.asNameMap()[j['auth']] ?? SshAuth.key,
    tags: [for (final t in (j['tags'] as List? ?? const [])) '$t'],
    hostKey: j['hostKey'] as String?,
  );
}

@immutable
class ContainerInfo {
  const ContainerInfo({
    required this.id,
    required this.name,
    required this.image,
    required this.status,
    required this.state,
    this.ports = '',
  });

  final String id;
  final String name;
  final String image;
  final String status;

  /// running, exited, restarting, paused…
  final String state;
  final String ports;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'image': image,
    'status': status,
    'state': state,
    'ports': ports,
  };

  factory ContainerInfo.fromJson(Map<String, Object?> j) => ContainerInfo(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    image: j['image'] as String? ?? '',
    status: j['status'] as String? ?? '',
    state: j['state'] as String? ?? '',
    ports: j['ports'] as String? ?? '',
  );

  bool get isRunning => state == 'running';
  bool get isHealthy => isRunning && !status.toLowerCase().contains('unhealthy');
}

@immutable
class ServiceInfo {
  const ServiceInfo({
    required this.name,
    required this.active,
    required this.sub,
    required this.description,
  });

  final String name;
  final String active;
  final String sub;
  final String description;

  Map<String, Object?> toJson() => {'name': name, 'active': active, 'sub': sub, 'description': description};

  factory ServiceInfo.fromJson(Map<String, Object?> j) => ServiceInfo(
    name: j['name'] as String? ?? '',
    active: j['active'] as String? ?? '',
    sub: j['sub'] as String? ?? '',
    description: j['description'] as String? ?? '',
  );

  bool get isHealthy => active == 'active';
  bool get isFailed => active == 'failed';
}

@immutable
class ProcessInfo {
  const ProcessInfo({
    required this.pid,
    required this.command,
    required this.cpu,
    required this.memory,
  });

  final int pid;
  final String command;
  final double cpu;
  final double memory;

  Map<String, Object?> toJson() => {'pid': pid, 'command': command, 'cpu': cpu, 'memory': memory};

  factory ProcessInfo.fromJson(Map<String, Object?> j) => ProcessInfo(
    pid: (j['pid'] as num?)?.toInt() ?? 0,
    command: j['command'] as String? ?? '',
    cpu: (j['cpu'] as num?)?.toDouble() ?? 0,
    memory: (j['memory'] as num?)?.toDouble() ?? 0,
  );
}

@immutable
class ServerSnapshot {
  const ServerSnapshot({
    required this.at,
    required this.hostname,
    required this.os,
    required this.uptime,
    required this.cores,
    required this.load1,
    required this.load5,
    required this.load15,
    required this.memUsedMb,
    required this.memTotalMb,
    required this.diskUsedKb,
    required this.diskTotalKb,
    required this.diskPercent,
    required this.hasDocker,
    required this.hasSystemd,
    required this.containers,
    required this.services,
    required this.processes,
  });

  final DateTime at;
  final String hostname;
  final String os;
  final String uptime;
  final int cores;
  final double load1;
  final double load5;
  final double load15;
  final int memUsedMb;
  final int memTotalMb;
  final int diskUsedKb;
  final int diskTotalKb;
  final double diskPercent;
  final bool hasDocker;
  final bool hasSystemd;
  final List<ContainerInfo> containers;
  final List<ServiceInfo> services;
  final List<ProcessInfo> processes;

  Map<String, Object?> toJson() => {
    'at': at.toIso8601String(),
    'hostname': hostname,
    'os': os,
    'uptime': uptime,
    'cores': cores,
    'load1': load1,
    'load5': load5,
    'load15': load15,
    'memUsedMb': memUsedMb,
    'memTotalMb': memTotalMb,
    'diskUsedKb': diskUsedKb,
    'diskTotalKb': diskTotalKb,
    'diskPercent': diskPercent,
    'hasDocker': hasDocker,
    'hasSystemd': hasSystemd,
    'containers': [for (final c in containers) c.toJson()],
    'services': [for (final s in services) s.toJson()],
    'processes': [for (final p in processes) p.toJson()],
  };

  /// Returns null when [j] isn't a snapshot this version can read.
  static ServerSnapshot? tryFromJson(Object? j) {
    if (j is! Map) return null;
    final at = DateTime.tryParse(j['at'] as String? ?? '');
    if (at == null) return null;
    List<Map<String, Object?>> list(String k) => [
      for (final e in (j[k] as List? ?? const [])) if (e is Map) e.cast<String, Object?>(),
    ];
    num n(String k) => j[k] as num? ?? 0;
    return ServerSnapshot(
      at: at,
      hostname: j['hostname'] as String? ?? '',
      os: j['os'] as String? ?? '',
      uptime: j['uptime'] as String? ?? '',
      cores: n('cores').toInt(),
      load1: n('load1').toDouble(),
      load5: n('load5').toDouble(),
      load15: n('load15').toDouble(),
      memUsedMb: n('memUsedMb').toInt(),
      memTotalMb: n('memTotalMb').toInt(),
      diskUsedKb: n('diskUsedKb').toInt(),
      diskTotalKb: n('diskTotalKb').toInt(),
      diskPercent: n('diskPercent').toDouble(),
      hasDocker: j['hasDocker'] == true,
      hasSystemd: j['hasSystemd'] == true,
      containers: [for (final c in list('containers')) ContainerInfo.fromJson(c)],
      services: [for (final s in list('services')) ServiceInfo.fromJson(s)],
      processes: [for (final p in list('processes')) ProcessInfo.fromJson(p)],
    );
  }

  /// This snapshot with the numbers from a light probe; what runs on the box
  /// (containers, services, processes) and the static facts are kept.
  ServerSnapshot withNumbers(ServerSnapshot light) => ServerSnapshot(
    at: light.at,
    hostname: hostname,
    os: os,
    uptime: light.uptime.isEmpty ? uptime : light.uptime,
    cores: cores,
    load1: light.load1,
    load5: light.load5,
    load15: light.load15,
    memUsedMb: light.memUsedMb,
    memTotalMb: light.memTotalMb,
    diskUsedKb: light.diskUsedKb,
    diskTotalKb: light.diskTotalKb,
    diskPercent: light.diskPercent,
    hasDocker: hasDocker,
    hasSystemd: hasSystemd,
    containers: containers,
    services: services,
    processes: processes,
  );

  double get cpuPercent => (load1 / (cores <= 0 ? 1 : cores) * 100).clamp(0, 100);
  double get memPercent => memTotalMb == 0 ? 0 : (memUsedMb / memTotalMb * 100).clamp(0, 100);

  List<ServiceInfo> get failedServices => services.where((s) => s.isFailed).toList();
  List<ContainerInfo> get unhealthyContainers => containers.where((c) => !c.isHealthy).toList();

  /// Short list of things that need attention.
  List<String> get alerts => [
    if (cpuPercent >= 90) 'CPU load at ${cpuPercent.round()}%',
    if (memPercent >= 90) 'Memory at ${memPercent.round()}%',
    if (diskPercent >= 85) 'Disk at ${diskPercent.round()}%',
    for (final s in failedServices) 'Service ${s.name} failed',
    for (final c in unhealthyContainers) 'Container ${c.name} ${c.state}',
  ];

  bool get healthy => alerts.isEmpty;
}

@immutable
class CommandResult {
  const CommandResult({
    required this.command,
    required this.stdout,
    required this.stderr,
    required this.exitCode,
    required this.at,
    required this.elapsed,
  });

  final String command;
  final String stdout;
  final String stderr;
  final int? exitCode;
  final DateTime at;
  final Duration elapsed;

  bool get ok => exitCode == 0;

  String get combined {
    final b = StringBuffer();
    if (stdout.trim().isNotEmpty) b.writeln(stdout.trimRight());
    if (stderr.trim().isNotEmpty) b.writeln(stderr.trimRight());
    return b.isEmpty ? '(no output)' : b.toString().trimRight();
  }
}

/// A saved, named sequence of shell commands.
@immutable
class Runbook {
  const Runbook({
    required this.id,
    required this.name,
    required this.steps,
    this.description = '',
    this.serverId,
    this.stopOnError = true,
  });

  final String id;
  final String name;
  final String description;
  final List<String> steps;

  /// Default server to run on; null = ask.
  final String? serverId;
  final bool stopOnError;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'description': description,
    'steps': steps,
    'serverId': serverId,
    'stopOnError': stopOnError,
  };

  factory Runbook.fromJson(Map<String, Object?> j) => Runbook(
    id: '${j['id']}',
    name: '${j['name']}',
    description: '${j['description'] ?? ''}',
    steps: [for (final s in (j['steps'] as List? ?? const [])) '$s'],
    serverId: j['serverId'] as String?,
    stopOnError: j['stopOnError'] as bool? ?? true,
  );

  /// Ready-made runbooks offered on first use.
  static List<Runbook> starters() => const [
    Runbook(
      id: 'starter-health',
      name: 'Health check',
      description: 'Uptime, memory, disk and failed units at a glance.',
      steps: ['uptime', 'free -h', 'df -h /', 'systemctl --failed --no-pager || true'],
      stopOnError: false,
    ),
    Runbook(
      id: 'starter-compose-deploy',
      name: 'Deploy with Docker Compose',
      description: 'Pull the latest code and images, then recreate services.',
      steps: [
        'cd ~/app && git pull --ff-only',
        'cd ~/app && docker compose pull',
        'cd ~/app && docker compose up -d --remove-orphans',
        'docker image prune -f',
      ],
    ),
    Runbook(
      id: 'starter-cleanup',
      name: 'Reclaim disk space',
      description: 'Prune Docker leftovers and vacuum old journal logs.',
      steps: ['docker system prune -f', 'sudo journalctl --vacuum-time=7d', 'df -h /'],
      stopOnError: false,
    ),
  ];
}
