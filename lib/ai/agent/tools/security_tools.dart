import '../../../core/util/format.dart';
import '../../../ops/disk_usage.dart';
import '../../../ops/models.dart';
import '../../../ops/parsers.dart' show shellQuote;
import '../../../ops/security_check.dart';
import '../../../ops/ops_state.dart' show SshPool;
import '../tool.dart';
import 'github_tools.dart' show fnTool;

/// A read-only security audit the agent can run before hardening a box.
AgentTool securityTool({required List<ServerProfile> servers, required SshPool pool}) {
  final names = [for (final s in servers) s.name];
  return fnTool(
    name: 'security_check',
    description:
        'Read-only security audit of a server: SSH root/password login, pending security updates, auto-updates, '
        'reboot-required, failed SSH logins and fail2ban, firewall, databases or the Docker API exposed on all '
        'interfaces, extra UID 0 accounts, passwordless users. Returns findings worst first with a score and fix '
        'commands. Run it before and after hardening.',
    parameters: schema({'server': str('Server name. Defaults to ${servers.first.name}.', oneOf: names)}),
    label: (i) => 'security check ${i['server'] ?? servers.first.name}',
    run: (input) async {
      final key = (input.opt('server') ?? servers.first.name).toLowerCase();
      final server = servers.firstWhere(
        (s) => s.name.toLowerCase() == key || s.host.toLowerCase() == key,
        orElse: () => throw ToolInputError('Unknown server "$key". Known: ${names.join(', ')}'),
      );
      final conn = await pool.connect(server.id);
      final r = await conn.run('sh -c ${shellQuote(securityScript)}', timeout: const Duration(seconds: 90));
      final f = parseSecurity(r.stdout);
      return [
        'Score ${securityScore(f)}/100 on ${server.name}',
        for (final x in f)
          '[${x.posture.name}] ${x.title}${x.detail.isEmpty ? '' : ' — ${x.detail}'}${x.fix == null ? '' : '\n    fix: ${x.fix}'}',
      ].join('\n');
    },
  );
}

/// Where a server's disk went and what is safe to reclaim.
AgentTool diskTool({required List<ServerProfile> servers, required SshPool pool}) {
  final names = [for (final s in servers) s.name];
  return fnTool(
    name: 'disk_usage',
    description:
        'Read-only disk breakdown of a server: usage and inodes per mount, the directories actually responsible, '
        'files over 200 MB, and reclaimable space (journal, APT cache, rotated logs, old temp files, Docker images, '
        'build cache, volumes, deleted-but-open files) with the command for each. Use it for any disk-full alert.',
    parameters: schema({'server': str('Server name. Defaults to ${servers.first.name}.', oneOf: names)}),
    label: (i) => 'disk usage ${i['server'] ?? servers.first.name}',
    run: (input) async {
      final key = (input.opt('server') ?? servers.first.name).toLowerCase();
      final server = servers.firstWhere(
        (s) => s.name.toLowerCase() == key || s.host.toLowerCase() == key,
        orElse: () => throw ToolInputError('Unknown server "$key". Known: ${names.join(', ')}'),
      );
      final conn = await pool.connect(server.id);
      final r = parseDisk(
        (await conn.run('sh -c ${shellQuote(diskScript)}', timeout: const Duration(minutes: 3))).stdout,
      );
      return [
        for (final m in r.mounts)
          '${m.mount}: ${formatBytes(m.used)} of ${formatBytes(m.size)} (${(m.pct * 100).round()}%)${m.inodePct == null ? '' : ', inodes ${m.inodePct}%'}',
        '',
        'Largest directories:',
        for (final d in r.dirs) '  ${formatBytes(d.bytes).padLeft(9)}  ${d.path}',
        if (r.files.isNotEmpty) ...[
          '',
          'Files over 200 MB:',
          for (final f in r.files) '  ${formatBytes(f.bytes).padLeft(9)}  ${f.path}',
        ],
        if (r.reclaim.isNotEmpty) ...[
          '',
          'Reclaimable:',
          for (final x in r.reclaim)
            '  ${formatBytes(x.bytes).padLeft(9)}  ${x.title}${x.safe ? '' : ' (CAUTION)'}: ${x.command}${x.note.isEmpty ? '' : ' — ${x.note}'}',
        ],
      ].join('\n');
    },
  );
}
