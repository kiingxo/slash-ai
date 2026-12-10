import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/tunnel/tunnel.dart';
import 'ops_widgets.dart';

/// Open tunnels, app-wide.
class Tunnels extends Notifier<List<Tunnel>> {
  @override
  List<Tunnel> build() {
    ref.onDispose(() {
      for (final t in state) {
        unawaited(t.close());
      }
    });
    return const [];
  }

  Future<Tunnel> open(String serverId, String host, int port) async {
    final existing = state.where((t) => t.serverId == serverId && t.remoteHost == host && t.remotePort == port).firstOrNull;
    if (existing != null) return existing;
    final pool = ref.read(sshPoolProvider);
    final t = await openTunnel(serverId: serverId, connect: () => pool.connect(serverId), remoteHost: host, remotePort: port);
    t.changes.listen((_) => state = [...state]);
    state = [...state, t];
    return t;
  }

  Future<void> close(Tunnel t) async {
    state = state.where((x) => x != t).toList();
    await t.close();
  }
}

final tunnelsProvider = NotifierProvider<Tunnels, List<Tunnel>>(Tunnels.new);

/// A port something listens on, on the server.
class ListeningPort {
  const ListeningPort(this.host, this.port, this.process);

  final String host;
  final int port;
  final String process;

  /// Loopback-only services are the ones a tunnel is for.
  bool get localOnly => host.startsWith('127.') || host == '::1' || host == 'localhost';

  String get guess => switch (port) {
    3000 => 'Grafana / web app',
    9090 => 'Prometheus',
    9093 => 'Alertmanager',
    15672 => 'RabbitMQ',
    8080 || 8000 || 8081 || 5000 || 4000 => 'web app',
    5432 => 'PostgreSQL',
    3306 => 'MySQL',
    6379 => 'Redis',
    27017 => 'MongoDB',
    9200 => 'Elasticsearch',
    5601 => 'Kibana',
    8086 => 'InfluxDB',
    19999 => 'Netdata',
    9000 => 'Portainer / MinIO',
    8200 => 'Vault',
    8500 => 'Consul',
    2375 || 2376 => 'Docker API',
    80 || 443 => 'web server',
    22 => 'SSH',
    _ => '',
  };

  bool get http => !const {5432, 3306, 6379, 27017, 22, 25, 53, 11211}.contains(port);
}

/// Parses `ss -ltnpH` output.
List<ListeningPort> parseListening(String out) {
  final seen = <String>{};
  final ports = <ListeningPort>[];
  for (final line in out.split('\n')) {
    final cols = line.trim().split(RegExp(r'\s+'));
    if (cols.length < 4) continue;
    final local = cols[3];
    final i = local.lastIndexOf(':');
    if (i < 0) continue;
    final port = int.tryParse(local.substring(i + 1));
    if (port == null) continue;
    var host = local.substring(0, i).replaceAll('[', '').replaceAll(']', '');
    final pct = host.indexOf('%');
    if (pct >= 0) host = host.substring(0, pct);
    final proc = RegExp(r'\(\("([^"]+)"').firstMatch(line)?.group(1) ?? '';
    if (!seen.add('$port')) continue;
    ports.add(ListeningPort(host == '*' ? '0.0.0.0' : host, port, proc));
  }
  ports.sort((a, b) => a.port.compareTo(b.port));
  return ports;
}

Future<void> showTunnelsSheet(BuildContext context, ServerProfile server) => showOpsSheet<void>(
  context,
  title: 'Tunnels · ${server.name}',
  builder: (_) => SheetBody(child: _TunnelsSheet(server: server)),
);

final _portsProvider = FutureProvider.autoDispose.family<List<ListeningPort>, String>((ref, serverId) async {
  final conn = await ref.read(sshPoolProvider).connect(serverId);
  final r = await conn.run('ss -ltnpH 2>/dev/null || sudo -n ss -ltnpH 2>/dev/null || netstat -ltnp 2>/dev/null | tail -n +3', timeout: const Duration(seconds: 20));
  return parseListening(r.stdout);
});

class _TunnelsSheet extends ConsumerStatefulWidget {
  const _TunnelsSheet({required this.server});

  final ServerProfile server;

  @override
  ConsumerState<_TunnelsSheet> createState() => _TunnelsSheetState();
}

class _TunnelsSheetState extends ConsumerState<_TunnelsSheet> {
  final _host = TextEditingController(text: '127.0.0.1');
  final _port = TextEditingController();
  int? _busy;

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    super.dispose();
  }

  Future<void> _open(String host, int port, {bool browse = true}) async {
    setState(() => _busy = port);
    try {
      final t = await ref.read(tunnelsProvider.notifier).open(widget.server.id, host, port);
      if (browse) await launchUrl(Uri.parse(t.localUrl), mode: LaunchMode.inAppBrowserView);
    } on Object catch (e) {
      if (mounted) showToast(context, 'Could not reach $host:$port from ${widget.server.name}: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    if (!tunnelsSupported) {
      return Text('Tunnels need the iOS, Android or desktop app.', style: TextStyle(color: p.textMuted));
    }
    final open = ref.watch(tunnelsProvider).where((t) => t.serverId == widget.server.id).toList();
    final ports = ref.watch(_portsProvider(widget.server.id));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Reach services that only listen on the server, like dashboards and admin panels, through SSH. '
          'Nothing is exposed to the internet; the phone end listens on 127.0.0.1 only.',
          style: TextStyle(color: p.textMuted, height: 1.45, fontSize: 13),
        ),
        if (open.isNotEmpty) ...[
          const SectionHeader('open', accent: true),
          for (final t in open)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              decoration: BoxDecoration(border: Border.all(color: p.accent), borderRadius: const BorderRadius.all(Radii.md)),
              child: Row(
                children: [
                  const StatusDot(pulse: true),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('${t.remoteHost}:${t.remotePort} → :${t.localPort}', style: SlashTheme.mono(size: 12.5, color: p.text)),
                        Text('${t.connections} conn · ↓${formatBytes(t.bytesIn)} ↑${formatBytes(t.bytesOut)}', style: SlashTheme.mono(size: 11, color: p.textFaint)),
                      ],
                    ),
                  ),
                  IconButton(tooltip: 'Open', onPressed: () => launchUrl(Uri.parse(t.localUrl), mode: LaunchMode.inAppBrowserView), icon: const Icon(Icons.open_in_browser_rounded)),
                  IconButton(tooltip: 'Close', onPressed: () => ref.read(tunnelsProvider.notifier).close(t), icon: const Icon(Icons.close_rounded)),
                ],
              ),
            ),
        ],
        const SectionHeader('listening on the server'),
        ports.when(
          loading: () => const LinearProgressIndicator(minHeight: 1),
          error: (e, _) => Text('$e', style: SlashTheme.mono(size: 11.5, color: p.danger)),
          data: (list) => list.isEmpty
              ? Text('No listening TCP ports found (ss may need sudo).', style: TextStyle(color: p.textFaint))
              : Column(
                  children: [
                    for (final lp in list.where((l) => l.port != 22))
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: SizedBox(width: 54, child: Text(':${lp.port}', style: SlashTheme.mono(size: 13, color: p.accent))),
                        title: Text([if (lp.guess.isNotEmpty) lp.guess, if (lp.process.isNotEmpty) lp.process].join(' · ').ifEmpty('unknown')),
                        subtitle: Text(lp.localOnly ? 'localhost only' : 'on ${lp.host}', style: SlashTheme.mono(size: 11, color: p.textFaint)),
                        trailing: _busy == lp.port
                            ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                            : TextButton(
                                onPressed: () => _open(lp.localOnly || lp.host == '0.0.0.0' || lp.host == '::' ? '127.0.0.1' : lp.host, lp.port, browse: lp.http),
                                child: Text(lp.http ? 'Open' : 'Tunnel'),
                              ),
                      ),
                  ],
                ),
        ),
        const SectionHeader('custom'),
        Row(
          children: [
            Expanded(flex: 3, child: TextField(controller: _host, decoration: const InputDecoration(labelText: 'Host (from the server)', isDense: true))),
            const SizedBox(width: 8),
            Expanded(flex: 2, child: TextField(controller: _port, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Port', isDense: true))),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () {
                final port = int.tryParse(_port.text.trim());
                if (port != null && port > 0 && port < 65536) unawaited(_open(_host.text.trim().ifEmpty('127.0.0.1'), port));
              },
              child: const Text('Open'),
            ),
          ],
        ),
        const SizedBox(height: Space.sm),
        Text('Other hosts work too, e.g. a database on the private network that only this server can reach.',
            style: TextStyle(color: p.textFaint, fontSize: 12)),
      ],
    );
  }
}

extension on String {
  String ifEmpty(String other) => isEmpty ? other : this;
}
