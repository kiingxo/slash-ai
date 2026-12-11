import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../shell/page_scaffold.dart';
import 'alerts_page.dart';
import 'ops_widgets.dart';
import 'runbooks.dart';
import 'server_form.dart';

export 'alerts_page.dart' show AlertsPage;
export 'logs_page.dart' show LogsPage;
export 'server_page.dart' show ServerPage;
export 'terminal_page.dart' show TerminalPage;

/// Servers home: live server cards plus runbooks.
class OpsPage extends ConsumerStatefulWidget {
  const OpsPage({super.key});

  @override
  ConsumerState<OpsPage> createState() => _OpsPageState();
}

class _OpsPageState extends ConsumerState<OpsPage> with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: 2, vsync: this)..addListener(_onTab);

  void _onTab() {
    if (!_tabs.indexIsChanging) setState(() {});
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const PageScaffold(title: 'Servers', body: SshUnavailable());
    final servers = ref.watch(serversProvider);
    final runbooks = ref.watch(runbooksProvider);
    final onServers = _tabs.index == 0;
    final showFab = onServers ? servers.isNotEmpty : runbooks.isNotEmpty;
    return PageScaffold(
      title: 'Servers',
      subtitle: servers.isEmpty
          ? 'Monitor and operate over SSH'
          : '${servers.length} server${servers.length == 1 ? '' : 's'} · ${runbooks.length} runbook${runbooks.length == 1 ? '' : 's'}',
      actions: [
        const AlertsButton(),
        PopupMenuButton<String>(
          tooltip: 'Fleet tools',
          icon: const Icon(Icons.more_horiz_rounded),
          onSelected: (route) => context.push(route),
          itemBuilder: (_) => [
            if (servers.length > 1)
              const PopupMenuItem(value: Routes.fleetRun, child: ListTile(leading: Icon(Icons.terminal_rounded), title: Text('Run on every server'))),
            const PopupMenuItem(value: Routes.uptime, child: ListTile(leading: Icon(Icons.monitor_heart_outlined), title: Text('Uptime'))),
            const PopupMenuItem(value: Routes.handoff, child: ListTile(leading: Icon(Icons.assignment_turned_in_outlined), title: Text('On-call handoff'))),
            const PopupMenuItem(value: '/ops/audit', child: ListTile(leading: Icon(Icons.receipt_long_outlined), title: Text('Audit log'))),
          ],
        ),
        if (!context.isCompact && showFab)
          Padding(
            padding: const EdgeInsets.only(right: Space.sm),
            child: FilledButton.icon(
              onPressed: () => onServers ? showServerForm(context) : showRunbookEditor(context),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(onServers ? 'Add server' : 'New runbook'),
            ),
          ),
      ],
      bottom: TabBar(
        controller: _tabs,
        isScrollable: true,
        tabAlignment: TabAlignment.start,
        tabs: [
          const Tab(text: 'SERVERS'),
          const Tab(text: 'RUNBOOKS'),
        ],
      ),
      floatingActionButton: context.isCompact && showFab
          ? FloatingActionButton.extended(
              onPressed: () => onServers ? showServerForm(context) : showRunbookEditor(context),
              icon: const Icon(Icons.add_rounded),
              label: Text(onServers ? 'Add server' : 'New runbook'),
            )
          : null,
      body: TabBarView(
        controller: _tabs,
        children: [
          servers.isEmpty ? const _NoServers() : _ServerGrid(servers: servers),
          const RunbooksView(),
        ],
      ),
    );
  }
}

class _NoServers extends StatelessWidget {
  const _NoServers();

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget feature(IconData icon, String text) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(icon, size: 18, color: p.accent),
          const SizedBox(width: Space.md),
          Expanded(
            child: Text(text, style: TextStyle(color: p.textMuted, fontSize: 13.5)),
          ),
        ],
      ),
    );
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: p.accentSoft,
                  borderRadius: const BorderRadius.all(Radii.lg),
                  border: Border.all(color: p.accent.withValues(alpha: 0.35)),
                ),
                child: Icon(Icons.dns_rounded, color: p.accent, size: 28),
              ),
              const SizedBox(height: Space.lg),
              Text('Connect your first server', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: Space.sm),
              Text(
                'Slash connects over SSH with a key or password and keeps you on top of it from your pocket.',
                textAlign: TextAlign.center,
                style: TextStyle(color: p.textMuted, height: 1.45),
              ),
              const SizedBox(height: Space.lg),
              Panel(
                child: Column(
                  children: [
                    feature(Icons.monitor_heart_rounded, 'Live CPU, memory and disk with alerts'),
                    feature(Icons.view_in_ar_rounded, 'Restart Docker containers and systemd services'),
                    feature(Icons.terminal_rounded, 'Full terminal and live log tails'),
                    feature(Icons.playlist_play_rounded, 'Runbooks for deploys and cleanups'),
                    feature(
                      Icons.auto_awesome_rounded,
                      'An agent that works inside the server, with autonomy you set per server',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Space.xl),
              FilledButton.icon(
                onPressed: () => showServerForm(context),
                icon: const Icon(Icons.add_rounded),
                label: const Text('Add server'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ServerGrid extends StatelessWidget {
  const _ServerGrid({required this.servers});

  final List<ServerProfile> servers;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        const gap = Space.md;
        final pad = context.isCompact ? Space.md : Space.lg;
        final cols = ((box.maxWidth - pad * 2 + gap) / (340 + gap)).floor().clamp(1, 4);
        final rows = <List<ServerProfile>>[
          for (var i = 0; i < servers.length; i += cols) servers.sublist(i, (i + cols).clamp(0, servers.length)),
        ];
        return ListView.separated(
          padding: EdgeInsets.fromLTRB(pad, Space.md, pad, 96),
          itemCount: rows.length,
          separatorBuilder: (_, _) => const SizedBox(height: gap),
          itemBuilder: (context, r) => IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var c = 0; c < cols; c++) ...[
                  if (c > 0) const SizedBox(width: gap),
                  Expanded(child: c < rows[r].length ? ServerCard(server: rows[r][c]) : const SizedBox.shrink()),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Live summary card for one server.
class ServerCard extends ConsumerWidget {
  const ServerCard({super.key, required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final t = ref.watch(telemetryProvider(server.id));
    final snap = t.snapshot;
    final status = telemetryStatus(t);
    return Panel(
      onTap: () => context.go(Routes.server(server.id)),
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.xs, Space.lg),
      borderColor: status.tone == Tone.danger
          ? p.danger.withValues(alpha: 0.35)
          : status.tone == Tone.warning
          ? p.warning.withValues(alpha: 0.35)
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusDot(tone: status.tone, pulse: status.pulse),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Text(
                  server.name,
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (t.refreshing && snap != null)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: SizedBox.square(
                    dimension: 10,
                    child: CircularProgressIndicator(strokeWidth: 1.5, color: p.textFaint),
                  ),
                ),
              Pill(status.label, tone: status.tone),
              _ServerMenu(server: server),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(right: Space.md),
            child: Text(
              server.endpoint,
              style: SlashTheme.mono(size: 11.5, color: p.textFaint),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (server.tags.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            Wrap(spacing: 4, runSpacing: 4, children: [for (final tag in server.tags) Pill(tag)]),
          ],
          const SizedBox(height: Space.md),
          Padding(
            padding: const EdgeInsets.only(right: Space.md),
            child: t.error != null && snap == null
                ? Text(
                    t.error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: p.danger, height: 1.35),
                  )
                : Row(
                    children: [
                      Expanded(
                        child: MetricTile(label: 'CPU', percent: snap?.cpuPercent, history: t.cpu),
                      ),
                      const SizedBox(width: Space.md),
                      Expanded(
                        child: MetricTile(label: 'MEM', percent: snap?.memPercent, history: t.memory),
                      ),
                      const SizedBox(width: Space.md),
                      Expanded(
                        child: MetricTile(label: 'DISK', percent: snap?.diskPercent, history: t.disk),
                      ),
                    ],
                  ),
          ),
          if (snap != null && snap.alerts.isEmpty) ...[
            const SizedBox(height: Space.sm),
            Padding(
              padding: const EdgeInsets.only(right: Space.md),
              child: Text(
                serverFacts(snap),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: SlashTheme.mono(size: 11, color: p.textFaint),
              ),
            ),
          ],
          if (snap != null && snap.alerts.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            Padding(
              padding: const EdgeInsets.only(right: Space.md),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, size: 14, color: p.warning),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      snap.alerts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: p.warning),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// What runs on the box, in one line: uptime, apps, services.
String serverFacts(ServerSnapshot s) {
  final up = s.uptime.split(',').first.trim();
  final running = s.containers.where((c) => c.isRunning).length;
  final failed = s.failedServices.length;
  return [
    if (up.isNotEmpty) 'up $up',
    if (s.hasDocker) '$running/${s.containers.length} apps running',
    if (s.hasSystemd) failed > 0 ? '$failed services failed' : '${s.services.length} services',
    'load ${s.load1.toStringAsFixed(2)}',
  ].join(' · ');
}

class _ServerMenu extends ConsumerWidget {
  const _ServerMenu({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) => PopupMenuButton<String>(
    tooltip: 'Server actions',
    icon: const Icon(Icons.more_vert_rounded, size: 20),
    onSelected: (v) async {
      switch (v) {
        case 'terminal':
          await context.push(Routes.terminal(server.id));
        case 'edit':
          await showServerForm(context, server: server);
        case 'hostkey':
          await resetHostKey(context, ref, server);
        case 'delete':
          await deleteServer(context, ref, server);
      }
    },
    itemBuilder: (_) => [
      const PopupMenuItem(
        value: 'terminal',
        child: ListTile(leading: Icon(Icons.terminal_rounded), title: Text('Open terminal'), dense: true),
      ),
      const PopupMenuItem(
        value: 'edit',
        child: ListTile(leading: Icon(Icons.edit_rounded), title: Text('Edit'), dense: true),
      ),
      PopupMenuItem(
        value: 'hostkey',
        enabled: server.hostKey != null,
        child: const ListTile(leading: Icon(Icons.key_off_rounded), title: Text('Reset trusted host key'), dense: true),
      ),
      const PopupMenuDivider(),
      const PopupMenuItem(
        value: 'delete',
        child: ListTile(leading: Icon(Icons.delete_outline_rounded), title: Text('Remove'), dense: true),
      ),
    ],
  );
}
