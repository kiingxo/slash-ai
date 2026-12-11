import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../agent/server_agent_panel.dart';
import 'disk_sheet.dart';
import 'scheduled_sheet.dart';
import 'security_sheet.dart';
import 'tunnels.dart';
import 'native/slashd_panel.dart';
import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../agent/agent_state.dart';
import '../shell/page_scaffold.dart';
import 'alerts_page.dart';
import 'ops_widgets.dart';
import 'server_form.dart';
import 'server_sections.dart';

/// Live dashboard for one server.
class ServerPage extends ConsumerWidget {
  const ServerPage({super.key, required this.serverId});

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final server = ref.watch(serversProvider.select((list) => list.where((s) => s.id == serverId).firstOrNull));
    if (kIsWeb) return const PageScaffold(title: 'Server', showBack: true, body: SshUnavailable());
    if (server == null) {
      return PageScaffold(
        title: 'Server',
        showBack: true,
        body: EmptyState(
          icon: Icons.dns_outlined,
          title: 'Server not found',
          message: 'It may have been removed on this device.',
          action: OutlinedButton(onPressed: () => context.go(Routes.ops), child: const Text('All servers')),
        ),
      );
    }
    final t = ref.watch(telemetryProvider(serverId));
    final snap = t.snapshot;
    void refresh() => ref.read(telemetryProvider(serverId).notifier).refresh();

    return PageScaffold(
      title: server.name,
      subtitle: server.endpoint,
      showBack: true,
      actions: [
        AlertsButton(serverId: serverId),
        IconButton(
          tooltip: 'Refresh',
          onPressed: t.refreshing ? null : refresh,
          icon: t.refreshing
              ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.refresh_rounded),
        ),
        PopupMenuButton<String>(
          tooltip: 'More',
          onSelected: (v) async {
            switch (v) {
              case 'edit':
                await showServerForm(context, server: server);
              case 'hostkey':
                await resetHostKey(context, ref, server);
              case 'delete':
                if (await deleteServer(context, ref, server) && context.mounted) context.go(Routes.ops);
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(
              value: 'edit',
              child: ListTile(leading: Icon(Icons.edit_rounded), title: Text('Edit server'), dense: true),
            ),
            PopupMenuItem(
              value: 'hostkey',
              enabled: server.hostKey != null,
              child: const ListTile(
                leading: Icon(Icons.key_off_rounded),
                title: Text('Reset trusted host key'),
                dense: true,
              ),
            ),
            const PopupMenuItem(
              value: 'delete',
              child: ListTile(leading: Icon(Icons.delete_outline_rounded), title: Text('Remove'), dense: true),
            ),
          ],
        ),
      ],
      body: snap == null
          ? (t.error != null
                ? _ConnectionError(server: server, error: t.error!, onRetry: refresh)
                : LoadingState(label: 'Connecting to ${server.endpoint}…'))
          : RefreshIndicator(
              onRefresh: () => ref.read(telemetryProvider(serverId).notifier).refresh(),
              child: _Dashboard(server: server, telemetry: t, snapshot: snap),
            ),
    );
  }
}

class _ConnectionError extends StatelessWidget {
  const _ConnectionError({required this.server, required this.error, required this.onRetry});

  final ServerProfile server;
  final String error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 40, color: p.danger),
              const SizedBox(height: Space.md),
              Text(
                'Could not connect to ${server.name}',
                style: context.text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Space.md),
              Panel(
                padding: const EdgeInsets.all(Space.md),
                borderColor: p.danger.withValues(alpha: 0.35),
                child: SelectableText(error, style: SlashTheme.mono(size: 12, color: p.textMuted)),
              ),
              const SizedBox(height: Space.lg),
              Wrap(
                spacing: Space.sm,
                runSpacing: Space.sm,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: onRetry,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('Retry'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showServerForm(context, server: server),
                    icon: const Icon(Icons.edit_rounded, size: 18),
                    label: const Text('Edit connection'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Dashboard extends ConsumerWidget {
  const _Dashboard({required this.server, required this.telemetry, required this.snapshot});

  final ServerProfile server;
  final ServerTelemetry telemetry;
  final ServerSnapshot snapshot;

  void _askAgent(BuildContext context, WidgetRef ref) {
    final alerts = snapshot.alerts;
    final id = startAgent(
      ref,
      mode: AgentMode.ops,
      prompt:
          'Check the health of server "${server.name}" and investigate anything abnormal: '
          '${alerts.isEmpty ? 'no alerts are currently firing' : alerts.join('; ')}',
      title: 'Ops: ${server.name}',
    );
    context.go(Routes.agentSession(id));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final wide = !context.isCompact && MediaQuery.sizeOf(context).width >= 900;
    final top = <Widget>[
      _Header(server: server, telemetry: telemetry, snapshot: snapshot),
      IncidentBanner(serverId: server.id),
      if (snapshot.alerts.isNotEmpty && !telemetry.stale) _AgentCta(alerts: snapshot.alerts, onTap: () => _askAgent(context, ref)),
      // One row on phones; the Live tab below carries history and the moving numbers.
      _Gauges(telemetry: telemetry, snapshot: snapshot, compact: !wide),
      if (snapshot.alerts.isNotEmpty) _Alerts(alerts: snapshot.alerts),
      _QuickActions(server: server),
    ];
    final tabs = _ServerTabs(server: server, snapshot: snapshot);
    Widget column(List<Widget> children) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < children.length; i++) ...[if (i > 0) const SizedBox(height: Space.md), children[i]],
      ],
    );
    final pad = context.isCompact ? Space.md : Space.lg;
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
      children: [
        if (wide)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 5, child: column(top)),
              const SizedBox(width: Space.lg),
              Expanded(flex: 6, child: tabs),
            ],
          )
        else
          column([...top, tabs]),
      ],
    );
  }
}

enum _Tab { workloads, live, agent, changes }

/// One section at a time below the overview, so the page stays short.
class _ServerTabs extends StatefulWidget {
  const _ServerTabs({required this.server, required this.snapshot});

  final ServerProfile server;
  final ServerSnapshot snapshot;

  @override
  State<_ServerTabs> createState() => _ServerTabsState();
}

class _ServerTabsState extends State<_ServerTabs> {
  // Open on what runs on the box when there's something to show.
  late var _tab = widget.snapshot.containers.isNotEmpty || widget.snapshot.services.isNotEmpty
      ? _Tab.workloads
      : _Tab.live;

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    final trouble = s.unhealthyContainers.length + s.failedServices.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LineTabs<_Tab>(
          selected: _tab,
          onSelect: (t) => setState(() => _tab = t),
          tabs: [
            LineTab(_Tab.workloads, s.containers.isNotEmpty ? 'Apps' : 'Services', alert: trouble > 0),
            const LineTab(_Tab.live, 'Live'),
            const LineTab(_Tab.agent, 'Agent'),
            const LineTab(_Tab.changes, 'Changes'),
          ],
        ),
        const SizedBox(height: Space.sm),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 160),
          child: KeyedSubtree(
            key: ValueKey(_tab),
            child: switch (_tab) {
              _Tab.live => SlashdPanel(server: widget.server),
              _Tab.agent => ServerAgentPanel(server: widget.server),
              _Tab.changes => SlashdPanel(server: widget.server, view: SlashdView.changes),
              _Tab.workloads => ServerSections(server: widget.server, snapshot: s),
            },
          ),
        ),
      ],
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.server, required this.telemetry, required this.snapshot});

  final ServerProfile server;
  final ServerTelemetry telemetry;
  final ServerSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final status = telemetryStatus(telemetry);
    Widget fact(IconData icon, String text) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: p.textFaint),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            text,
            style: TextStyle(fontSize: 12.5, color: p.textMuted),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusDot(tone: status.tone, pulse: status.pulse),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Text(
                  snapshot.hostname,
                  style: SlashTheme.mono(size: 14, color: p.text, weight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Pill(status.label, tone: status.tone),
            ],
          ),
          const SizedBox(height: Space.sm),
          Wrap(
            spacing: Space.lg,
            runSpacing: 6,
            children: [
              fact(Icons.computer_rounded, snapshot.os),
              fact(Icons.schedule_rounded, 'up ${_shortUptime(snapshot.uptime)}'),
              fact(
                Icons.memory_rounded,
                '${snapshot.cores} cores · ${formatBytes(snapshot.memTotalMb * 1024 * 1024)} RAM',
              ),
            ],
          ),
          if (server.tags.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            Wrap(spacing: 4, runSpacing: 4, children: [for (final t in server.tags) Pill(t)]),
          ],
          if (telemetry.error != null) ...[
            const SizedBox(height: Space.md),
            Row(
              children: [
                Icon(Icons.link_off_rounded, size: 16, color: p.danger),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Last refresh failed — showing data from ${timeAgo(snapshot.at)}. ${telemetry.error}',
                    style: TextStyle(fontSize: 12, color: p.danger),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _AgentCta extends StatelessWidget {
  const _AgentCta({required this.alerts, required this.onTap});

  final List<String> alerts;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      onTap: onTap,
      color: p.accentSoft,
      borderColor: p.accent.withValues(alpha: 0.45),
      padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: Space.md),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(color: p.accent, borderRadius: const BorderRadius.all(Radii.md)),
            child: Icon(Icons.auto_awesome_rounded, color: p.onAccent, size: 20),
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Ask the ops agent', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
                const SizedBox(height: 2),
                Text(
                  alerts.isEmpty
                      ? 'Run a health check and dig into anything unusual. Every command needs your OK.'
                      : 'Investigate ${alerts.length == 1 ? 'the alert' : '${alerts.length} alerts'} and propose fixes. Every command needs your OK.',
                  style: TextStyle(fontSize: 12.5, color: p.textMuted),
                ),
              ],
            ),
          ),
          Icon(Icons.arrow_forward_rounded, color: p.accent),
        ],
      ),
    );
  }
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final actions = <(IconData, String, VoidCallback)>[
      (Icons.terminal_rounded, 'Terminal', () => context.push(Routes.terminal(server.id))),
      (Icons.code_rounded, 'Run', () => showRunCommandSheet(context, server)),
      (Icons.radar_rounded, 'Sentinel', () => context.push(Routes.sentinel(server.id))),
      (Icons.smart_toy_outlined, 'Delegate', () => context.go(Routes.delegate(server: server.id))),
      (Icons.swap_horiz_rounded, 'Tunnel', () => showTunnelsSheet(context, server)),
      (Icons.shield_outlined, 'Security', () => showSecuritySheet(context, server)),
      (Icons.schedule_rounded, 'Scheduled', () => showScheduledSheet(context, server)),
      (Icons.pie_chart_outline_rounded, 'Disk', () => showDiskSheet(context, server)),
      (Icons.receipt_long_outlined, 'Audit', () => context.push(Routes.audit(server: server.id))),
      (Icons.notifications_none_rounded, 'Alerts', () => context.push(Routes.alerts)),
    ];
    const perRow = 5;
    Widget tile((IconData, String, VoidCallback) a) => Expanded(
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Material(
          color: p.surface,
          shape: RoundedRectangleBorder(borderRadius: const BorderRadius.all(Radii.md), side: BorderSide(color: p.border)),
          child: InkWell(
            borderRadius: const BorderRadius.all(Radii.md),
            onTap: a.$3,
            child: SizedBox(
              height: 58,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(a.$1, size: 19, color: p.text),
                  const SizedBox(height: 5),
                  Text(a.$2, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: p.textMuted)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return Column(
      children: [
        for (var i = 0; i < actions.length; i += perRow)
          Row(children: [for (final a in actions.skip(i).take(perRow)) tile(a)]),
      ],
    );
  }
}

class _Gauges extends StatelessWidget {
  const _Gauges({required this.telemetry, required this.snapshot, this.compact = false});

  final ServerTelemetry telemetry;
  final ServerSnapshot snapshot;

  /// One row of bars for phones.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final s = snapshot;
    if (compact) {
      Widget bar(String label, double v) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(label, style: SlashTheme.mono(size: 11, color: p.textFaint)),
                const Spacer(),
                Text('${v.round()}%', style: SlashTheme.mono(size: 12, weight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: const BorderRadius.all(Radii.sm),
              child: LinearProgressIndicator(
                value: (v / 100).clamp(0, 1),
                minHeight: 4,
                backgroundColor: p.border,
                color: percentColor(p, v),
              ),
            ),
          ],
        ),
      );
      return Panel(
        padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 12),
        child: Row(
          children: [
            bar('CPU', s.cpuPercent),
            const SizedBox(width: Space.md),
            bar('MEM', s.memPercent),
            const SizedBox(width: Space.md),
            bar('DISK', s.diskPercent),
            const SizedBox(width: Space.md),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text('LOAD', style: SlashTheme.mono(size: 11, color: p.textFaint)),
                Text(
                  s.load1.toStringAsFixed(2),
                  style: SlashTheme.mono(size: 12, weight: FontWeight.w600, color: s.load1 > s.cores ? p.warning : p.text),
                ),
              ],
            ),
          ],
        ),
      );
    }
    Widget gauge(String label, double v, List<double> history, String detail) => Expanded(
      child: Column(
        children: [
          RingGauge(percent: v, label: label, size: context.isCompact ? 72 : 84),
          const SizedBox(height: 6),
          Text(
            detail,
            style: TextStyle(fontSize: 11, color: p.textFaint),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: Space.sm),
          if (history.length > 1)
            Sparkline(values: history, height: 28, max: 100, color: percentColor(p, v))
          else
            const SizedBox(height: 28),
        ],
      ),
    );
    Widget load(String label, double v) => Column(
      children: [
        Text(
          v.toStringAsFixed(2),
          style: SlashTheme.mono(size: 13, color: v > s.cores ? p.warning : p.text, weight: FontWeight.w600),
        ),
        Text(label, style: TextStyle(fontSize: 11, color: p.textFaint)),
      ],
    );
    return Panel(
      child: Column(
        children: [
          Row(
            children: [
              gauge('CPU', s.cpuPercent, telemetry.cpu, '${s.cores} cores'),
              const SizedBox(width: Space.md),
              gauge(
                'MEM',
                s.memPercent,
                telemetry.memory,
                '${formatBytes(s.memUsedMb * 1048576)} / ${formatBytes(s.memTotalMb * 1048576)}',
              ),
              const SizedBox(width: Space.md),
              gauge(
                'DISK',
                s.diskPercent,
                telemetry.disk,
                '${formatBytes(s.diskUsedKb * 1024)} / ${formatBytes(s.diskTotalKb * 1024)}',
              ),
            ],
          ),
          Divider(height: Space.xl, color: p.border),
          Row(
            children: [
              Expanded(
                child: Text('Load average', style: TextStyle(fontSize: 12.5, color: p.textMuted), maxLines: 2),
              ),
              load('1 min', s.load1),
              const SizedBox(width: Space.md),
              load('5 min', s.load5),
              const SizedBox(width: Space.md),
              load('15 min', s.load15),
            ],
          ),
        ],
      ),
    );
  }
}

class _Alerts extends StatelessWidget {
  const _Alerts({required this.alerts});

  final List<String> alerts;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      borderColor: p.warning.withValues(alpha: 0.4),
      padding: const EdgeInsets.all(Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 18, color: p.warning),
              const SizedBox(width: Space.sm),
              Text(
                '${alerts.length} alert${alerts.length == 1 ? '' : 's'}',
                style: TextStyle(fontWeight: FontWeight.w700, color: p.warning),
              ),
            ],
          ),
          const SizedBox(height: Space.sm),
          for (final a in alerts)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 6, right: Space.sm, left: 4),
                    child: Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(color: p.warning, shape: BoxShape.circle),
                    ),
                  ),
                  Expanded(
                    child: Text(a, style: TextStyle(fontSize: 13, color: p.text)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// "10 weeks, 5 days, 14 hours, 57 minutes" -> "10 weeks, 5 days".
String _shortUptime(String up) {
  final parts = up.replaceFirst(RegExp(r'^up\s+'), '').split(',').map((e) => e.trim()).where((e) => e.isNotEmpty);
  return parts.take(2).join(', ');
}
