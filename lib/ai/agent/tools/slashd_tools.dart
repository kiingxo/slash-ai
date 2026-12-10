import 'dart:convert';

import '../../../ops/models.dart';
import '../../../ops/slashd/slashd_state.dart';
import '../tool.dart';
import 'github_tools.dart' show fnTool;

/// Deep server senses that come from slashd: a change timeline, log pattern
/// mining and detailed live metrics.
List<AgentTool> slashdTools({
  required List<ServerProfile> servers,
  required Future<SlashdHandle?> Function(String serverId) connect,
}) {
  if (servers.isEmpty) return const [];
  final names = [for (final s in servers) s.name];

  Future<SlashdHandle> handle(Map<String, Object?> input) async {
    final key = (input.opt('server') ?? servers.first.name).toLowerCase();
    final server = servers.firstWhere(
      (s) => s.name.toLowerCase() == key || s.host.toLowerCase() == key || s.id == key,
      orElse: () => throw ToolInputError('Unknown server "$key". Known: ${names.join(', ')}'),
    );
    final h = await connect(server.id);
    if (h == null) {
      throw ToolInputError(
        'slashd is not installed on ${server.name}. Use bash and server_status instead, and suggest installing '
        'slashd from the server page for timelines and log patterns.',
      );
    }
    return h;
  }

  final serverParam = str('Server name. Defaults to ${servers.first.name}.', oneOf: names);

  return [
    fnTool(
      name: 'server_timeline',
      description:
          'What changed on a server recently, newest last: config file edits (with versions), package '
          'installs/upgrades, service starts/stops/failures, container restarts and OOM kills, reboots, '
          'deploys (git HEAD changes). Use it first when something broke: incidents usually follow a change.',
      parameters: schema({'server': serverParam, 'since_minutes': integer('Look-back window (default 1440).')}),
      label: (i) => 'timeline ${i['server'] ?? servers.first.name}',
      run: (input) async {
        final h = await handle(input);
        final r = await h.client.call('timeline', {'since_minutes': input.optInt('since_minutes') ?? 1440}, const Duration(seconds: 90));
        final events = (r is List ? r : (r is Map ? r['events'] as List? ?? const [] : const [])).whereType<Map<String, dynamic>>().toList();
        if (events.isEmpty) return 'No recorded changes in that window.';
        return [
          for (final e in events.skip((events.length - 150).clamp(0, events.length)))
            '${e['ts']}  ${'${e['kind']}'.padRight(13)} ${e['title']}${e['detail'] == null || '${e['detail']}'.isEmpty ? '' : ' — ${e['detail']}'}',
        ].join('\n');
      },
    ),
    fnTool(
      name: 'log_patterns',
      description:
          'Mine a log into recurring message templates with counts and first/last seen, errors first '
          '(Drain clustering). Turns thousands of lines into the handful of distinct problems. Sources: a '
          'file path, a systemd unit, or a docker container.',
      parameters: schema({
        'server': serverParam,
        'kind': str('Log source kind.', oneOf: ['file', 'journal', 'docker']),
        'name': str('File path, unit name, or container name. Omit for the whole journal.'),
        'since_minutes': integer('Only lines from the last N minutes.'),
      }, required: ['kind']),
      label: (i) => 'log patterns · ${i['name'] ?? i['kind']}',
      run: (input) async {
        final h = await handle(input);
        final kind = input.need('kind');
        final name = input.opt('name');
        final source = switch (kind) {
          'file' => {'kind': 'file', 'path': name ?? (throw const ToolInputError('A file source needs "name" (the path).'))},
          'docker' => {'kind': 'docker', 'container': name ?? (throw const ToolInputError('A docker source needs "name".'))},
          _ => {'kind': 'journal', 'unit': ?name},
        };
        final r = await h.client.callMap('logs.patterns', {
          'source': source,
          'lines': 5000,
          'since_minutes': ?input.optInt('since_minutes'),
        }, const Duration(seconds: 90));
        final templates = (r['templates'] as List? ?? const []).whereType<Map<String, dynamic>>().take(40);
        final b = StringBuffer('${r['total_lines'] ?? '?'} lines\n');
        for (final t in templates) {
          b.writeln('[${t['level']}] ×${t['count']}  ${t['template']}${t['last_ts'] == null ? '' : '  (last ${t['last_ts']})'}');
        }
        return b.toString();
      },
    ),
    fnTool(
      name: 'server_metrics',
      description:
          'Detailed live metrics from a server: per-core CPU, iowait/steal, memory, every disk and inode '
          'use, network and disk throughput, top processes, containers with restarts, failed services. '
          'Pass history_minutes to also get the 1-minute trend (up to 7 days).',
      parameters: schema({'server': serverParam, 'history_minutes': integer('Also return the trend over this window.')}),
      label: (i) => 'metrics ${i['server'] ?? servers.first.name}',
      run: (input) async {
        final h = await handle(input);
        final snap = await h.client.callMap('metrics.snapshot');
        final out = <String, Object?>{'now': snap};
        final minutes = input.optInt('history_minutes');
        if (minutes != null) {
          final hist = await h.client.callMap('metrics.history', {'minutes': minutes.clamp(5, 10080)});
          final points = (hist['points'] as List? ?? const []);
          // Downsample to ≤ 120 points to keep the context small.
          final step = (points.length / 120).ceil().clamp(1, 1 << 20);
          out['history'] = [for (var i = 0; i < points.length; i += step) points[i]];
        }
        return const JsonEncoder.withIndent(' ').convert(out);
      },
    ),
  ];
}
