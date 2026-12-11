import 'dart:convert';

import 'parsers.dart' show safeName, shellQuote;

/// What `docker inspect` tells us about one container.
class ContainerDetail {
  const ContainerDetail({
    required this.env,
    required this.restartCount,
    this.startedAt,
    this.composeProject,
    this.composeService,
    this.workingDir,
    this.configFiles = const [],
    this.mounts = const [],
  });

  final List<MapEntry<String, String>> env;
  final int restartCount;
  final DateTime? startedAt;
  final String? composeProject;
  final String? composeService;
  final String? workingDir;
  final List<String> configFiles;

  /// `source → destination` pairs.
  final List<MapEntry<String, String>> mounts;

  /// Started by Docker Compose, so it can be pulled and recreated in place.
  bool get canRedeploy => composeProject != null && composeService != null && workingDir != null;
}

String inspectCommand(String name) {
  if (!safeName.hasMatch(name)) throw ArgumentError('Unsafe name: $name');
  return 'docker inspect --type container $name';
}

/// Parses `docker inspect` output (a JSON array with one object).
ContainerDetail parseInspect(String output) {
  final decoded = jsonDecode(output);
  final j = (decoded is List && decoded.isNotEmpty ? decoded.first : decoded) as Map<String, dynamic>;
  final config = j['Config'] as Map<String, dynamic>? ?? const {};
  final state = j['State'] as Map<String, dynamic>? ?? const {};
  final labels = (config['Labels'] as Map?)?.cast<String, dynamic>() ?? const {};
  String? label(String k) {
    final v = labels[k];
    return v is String && v.isNotEmpty ? v : null;
  }

  final env = <MapEntry<String, String>>[
    for (final e in (config['Env'] as List? ?? const []).whereType<String>())
      e.contains('=') ? MapEntry(e.substring(0, e.indexOf('=')), e.substring(e.indexOf('=') + 1)) : MapEntry(e, ''),
  ]..sort((a, b) => a.key.compareTo(b.key));
  final started = DateTime.tryParse(state['StartedAt'] as String? ?? '');
  return ContainerDetail(
    env: env,
    restartCount: (j['RestartCount'] as num?)?.toInt() ?? 0,
    // Docker reports 0001-01-01 for a container that never started.
    startedAt: started == null || started.year < 2000 ? null : started,
    composeProject: label('com.docker.compose.project'),
    composeService: label('com.docker.compose.service'),
    workingDir: label('com.docker.compose.project.working_dir'),
    configFiles: [
      for (final f in (label('com.docker.compose.project.config_files') ?? '').split(','))
        if (f.trim().isNotEmpty) f.trim(),
    ],
    mounts: [
      for (final m in (j['Mounts'] as List? ?? const []).whereType<Map<String, dynamic>>())
        MapEntry('${m['Source'] ?? m['Name'] ?? ''}', '${m['Destination'] ?? ''}'),
    ],
  );
}

/// Pulls the service's image and recreates just that service.
String redeployCommand(ContainerDetail d) {
  if (!d.canRedeploy) throw StateError('Not a Compose container');
  final compose = [
    'docker compose',
    '-p ${shellQuote(d.composeProject!)}',
    for (final f in d.configFiles) '-f ${shellQuote(f)}',
  ].join(' ');
  final svc = shellQuote(d.composeService!);
  return 'cd ${shellQuote(d.workingDir!)} && $compose pull $svc && $compose up -d --no-deps $svc';
}


// ---------------------------------------------------------------------------
// The service's .env file
// ---------------------------------------------------------------------------

/// The `.env` beside the Compose file, the one Compose (and Coolify) read.
String envFilePath(ContainerDetail d) => '${d.workingDir}/.env';

/// Prints the file, with sudo when this user can't read it; nothing if absent.
String envReadCommand(ContainerDetail d) {
  final f = shellQuote(envFilePath(d));
  return 'if [ -r $f ]; then cat $f; elif [ -e $f ]; then sudo -n cat $f; else exit 3; fi';
}

/// Backs the file up to `.env.slash.bak`, then writes stdin over it, keeping
/// its owner and mode.
String envWriteCommand(ContainerDetail d) {
  final f = shellQuote(envFilePath(d));
  final bak = shellQuote('${envFilePath(d)}.slash.bak');
  return 'if [ -w $f ]; then cp -p $f $bak && cat > $f; '
      'else sudo -n cp -p $f $bak && sudo -n tee $f > /dev/null; fi';
}

/// Recreates just this service so it picks up the new environment.
String applyEnvCommand(ContainerDetail d) {
  if (!d.canRedeploy) throw StateError('Not a Compose container');
  final compose = [
    'docker compose',
    '-p ${shellQuote(d.composeProject!)}',
    for (final f in d.configFiles) '-f ${shellQuote(f)}',
  ].join(' ');
  return 'cd ${shellQuote(d.workingDir!)} && $compose up -d --no-deps --force-recreate ${shellQuote(d.composeService!)}';
}

final _envLine = RegExp(r'^(export\s+)?[A-Za-z_][A-Za-z0-9_.]*=');

/// 1-based numbers of lines that are neither blank, a comment nor KEY=value.
List<int> envLineErrors(String text) => [
  for (final (i, l) in text.split('\n').indexed)
    if (l.trim().isNotEmpty && !l.trimLeft().startsWith('#') && !_envLine.hasMatch(l.trimLeft())) i + 1,
];

/// KEY → value as written (quotes kept), last one wins.
Map<String, String> envEntries(String text) => {
  for (final l in text.split('\n'))
    if (_envLine.hasMatch(l.trimLeft()))
      l.trimLeft().replaceFirst(RegExp(r'^export\s+'), '').split('=').first:
          l.trimLeft().substring(l.trimLeft().indexOf('=') + 1),
};

/// Which keys a save adds, removes or changes; values are never shown.
({List<String> added, List<String> removed, List<String> changed}) envDiff(String before, String after) {
  final a = envEntries(before), b = envEntries(after);
  return (
    added: [for (final k in b.keys) if (!a.containsKey(k)) k],
    removed: [for (final k in a.keys) if (!b.containsKey(k)) k],
    changed: [for (final k in b.keys) if (a.containsKey(k) && a[k] != b[k]) k],
  );
}
