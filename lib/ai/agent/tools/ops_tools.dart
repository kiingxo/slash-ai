import '../../../ops/models.dart';
import '../../../ops/ops_state.dart';
import '../tool.dart';
import 'github_tools.dart' show fnTool;

/// Server inspection (free) and command execution (approval-gated).
List<AgentTool> opsTools({
  required List<ServerProfile> servers,
  required SshPool pool,
}) {
  ServerProfile find(String key) {
    final q = key.toLowerCase();
    return servers.firstWhere(
      (s) => s.id == key || s.name.toLowerCase() == q || s.host.toLowerCase() == q,
      orElse: () => throw StateError('Unknown server "$key". Known: ${servers.map((s) => s.name).join(', ')}'),
    );
  }

  return [
    fnTool(
      name: 'list_servers',
      description: 'List the servers the user has saved.',
      label: (_) => 'List servers',
      run: (_) async => servers.isEmpty
          ? 'No servers saved.'
          : servers.map((s) => '${s.name}: ${s.endpoint}${s.tags.isEmpty ? '' : ' [${s.tags.join(', ')}]'}').join('\n'),
    ),
    fnTool(
      name: 'server_status',
      description:
          'Live health snapshot of a server: load, memory, disk, Docker '
          'containers, systemd services and top processes.',
      parameters: schema({'server': str('Server name or host.')}, required: ['server']),
      label: (i) => 'Check ${i['server']}',
      run: (input) async {
        final server = find(input.need('server'));
        final snap = await (await pool.connect(server.id)).snapshot();
        final out = StringBuffer()
          ..writeln('${snap.hostname} — ${snap.os}, up ${snap.uptime}')
          ..writeln('CPU ${snap.cpuPercent.toStringAsFixed(0)}% (load ${snap.load1}/${snap.load5}/${snap.load15}, ${snap.cores} cores)')
          ..writeln('Memory ${snap.memUsedMb}/${snap.memTotalMb} MB (${snap.memPercent.toStringAsFixed(0)}%)')
          ..writeln('Disk ${snap.diskPercent.toStringAsFixed(0)}%')
          ..writeln(snap.alerts.isEmpty ? 'No alerts.' : 'Alerts: ${snap.alerts.join('; ')}');
        if (snap.containers.isNotEmpty) {
          out.writeln('\nContainers:');
          for (final c in snap.containers) {
            out.writeln('- ${c.name} (${c.image}): ${c.status}');
          }
        }
        if (snap.services.isNotEmpty) {
          out.writeln('\nServices (failed first):');
          for (final s in snap.services.take(25)) {
            out.writeln('- ${s.name}: ${s.active}/${s.sub}');
          }
        }
        out.writeln('\nTop processes:');
        for (final p in snap.processes) {
          out.writeln('- ${p.command} (pid ${p.pid}) cpu ${p.cpu}% mem ${p.memory}%');
        }
        return out.toString();
      },
    ),
    fnTool(
      name: 'run_command',
      description:
          'Run a shell command on a server over SSH and return its output. '
          'The user sees and approves every command before it runs. Prefer '
          'read-only diagnostics; explain why before anything that changes state.',
      parameters: schema({
        'server': str('Server name or host.'),
        'command': str('The shell command to run.'),
      }, required: ['server', 'command']),
      risk: ToolRisk.live,
      label: (i) => '${i['server']}: ${i['command']}',
      run: (input) async {
        final server = find(input.need('server'));
        final r = await (await pool.connect(server.id)).run(input.need('command'));
        return 'exit ${r.exitCode ?? '?'} (${r.elapsed.inMilliseconds} ms)\n${r.combined}';
      },
    ),
  ];
}
