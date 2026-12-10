import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/alerts/alert_models.dart';
import '../../ops/alerts/alerts_state.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../shell/page_scaffold.dart';
import 'alert_sheets.dart';

Tone severityTone(Severity s) => switch (s) {
  Severity.critical => Tone.danger,
  Severity.warning => Tone.warning,
  Severity.info => Tone.info,
};

/// Incidents, rules, channels and per-server watchdogs. With [serverId] the
/// page is scoped to one server (fleet-wide rules still show).
class AlertsPage extends ConsumerWidget {
  const AlertsPage({super.key, this.serverId});

  final String? serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final servers = ref.watch(serversProvider);
    final server = serverId == null ? null : servers.where((s) => s.id == serverId).firstOrNull;
    final active = ref.watch(activeIncidentsProvider);
    final monitor = ref.watch(alertMonitorProvider);
    final scopedActive = serverId == null ? active : active.where((i) => i.serverId == serverId).toList();
    final pad = context.isCompact ? Space.md : Space.lg;
    return PageScaffold(
      title: server == null ? 'Alerts' : 'Alerts · ${server.name}',
      subtitle: scopedActive.isEmpty ? 'All clear' : '${scopedActive.length} open',
      showBack: true,
      actions: [
        IconButton(
          tooltip: 'Uptime history',
          onPressed: () => context.push(Routes.uptime),
          icon: const Icon(Icons.monitor_heart_outlined),
        ),
        IconButton(
          tooltip: 'Check now',
          onPressed: monitor.checking || !monitor.enabled
              ? null
              : () => unawaited(ref.read(alertMonitorProvider.notifier).check()),
          icon: monitor.checking
              ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.refresh_rounded),
        ),
      ],
      body: ListView(
        padding: EdgeInsets.fromLTRB(pad, Space.sm, pad, Space.xxl),
        children: [
          const _MonitorPanel(),
          const SizedBox(height: Space.md),
          _AlertTabs(
            serverId: serverId,
            open: scopedActive.isNotEmpty,
            servers: server == null ? servers : [server],
          ),
        ],
      ),
    );
  }
}

enum _AlertTab { incidents, rules, channels, watchdog }

/// One alerts section at a time, so the page stays short.
class _AlertTabs extends StatefulWidget {
  const _AlertTabs({required this.serverId, required this.open, required this.servers});

  final String? serverId;
  final bool open;
  final List<ServerProfile> servers;

  @override
  State<_AlertTabs> createState() => _AlertTabsState();
}

class _AlertTabsState extends State<_AlertTabs> {
  var _tab = _AlertTab.incidents;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LineTabs<_AlertTab>(
          selected: _tab,
          onSelect: (t) => setState(() => _tab = t),
          tabs: [
            LineTab(_AlertTab.incidents, 'Incidents', alert: widget.open),
            const LineTab(_AlertTab.rules, 'Rules'),
            const LineTab(_AlertTab.channels, 'Channels'),
            if (!kIsWeb) const LineTab(_AlertTab.watchdog, 'Watchdog'),
          ],
        ),
        KeyedSubtree(
          key: ValueKey(_tab),
          child: switch (_tab) {
            _AlertTab.incidents => _IncidentsSection(serverId: widget.serverId),
            _AlertTab.rules => _RulesSection(serverId: widget.serverId),
            _AlertTab.channels => const _ChannelsSection(),
            _AlertTab.watchdog => _WatchdogSection(servers: widget.servers),
          },
        ),
      ],
    );
  }
}

/// Rows inside one bordered container, separated by hairlines.
class RuledList extends StatelessWidget {
  const RuledList({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: p.border),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.all(Radii.lg),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, c) in children.indexed) ...[if (i > 0) Divider(height: 1, color: p.border), c],
            ],
          ),
        ),
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(Space.lg),
    child: Text(text, style: TextStyle(color: context.palette.textMuted, fontSize: 13, height: 1.4)),
  );
}

class _MonitorPanel extends ConsumerWidget {
  const _MonitorPanel();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final m = ref.watch(alertMonitorProvider);
    final errors = m.errors.length;
    final line = !m.enabled
        ? 'Off. Only installed watchdogs alert.'
        : m.lastCycle == null
        ? 'Checks every 60s while Slash is open.'
        : 'Last check ${timeAgo(m.lastCycle)}${errors > 0 ? ' · $errors unreachable' : ''}';
    return Padding(
      padding: const EdgeInsets.only(top: Space.sm),
      child: RuledList(
        children: [
          SizedBox(
            height: 56,
            child: Row(
              children: [
                const SizedBox(width: Space.md),
                StatusDot(
                  tone: !m.enabled ? Tone.neutral : (errors > 0 ? Tone.warning : Tone.success),
                  pulse: m.checking,
                ),
                const SizedBox(width: Space.sm),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Phone monitoring', style: TextStyle(fontWeight: FontWeight.w600)),
                      Text(
                        line,
                        style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.3),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: m.enabled,
                  onChanged: (v) => ref.read(alertSettingsProvider.notifier).setPhoneMonitoring(v),
                ),
                const SizedBox(width: Space.xs),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Incidents
// ---------------------------------------------------------------------------

class _IncidentsSection extends ConsumerWidget {
  const _IncidentsSection({this.serverId});

  final String? serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final all = ref.watch(incidentsProvider).where((i) => serverId == null || i.serverId == serverId).toList();
    final active = all.where((i) => i.active).toList()..sort((a, b) => b.severity.index.compareTo(a.severity.index));
    final recent = all.where((i) => !i.active).take(20).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          'incidents',
          trailing: recent.isEmpty
              ? null
              : SectionLink('clear resolved', onTap: () => ref.read(incidentsProvider.notifier).clearResolved()),
        ),
        RuledList(
          children: [
            if (all.isEmpty) const _Hint('Nothing has fired. Incidents land here and stay for history.'),
            for (final i in [...active, ...recent]) IncidentRow(incident: i),
          ],
        ),
      ],
    );
  }
}

/// One incident: severity tag, title, server and value, age.
class IncidentRow extends ConsumerWidget {
  const IncidentRow({super.key, required this.incident});

  final Incident incident;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final i = incident;
    final meta = [
      i.serverName,
      if (i.value.isNotEmpty) i.value,
      i.active ? 'for ${timeAgo(i.firedAt).replaceAll('just now', '<1m')}' : 'resolved ${timeAgo(i.resolvedAt)}',
      if (i.source == IncidentSource.watchdog) 'watchdog',
    ].join(' · ');
    return InkWell(
      onTap: () => showIncidentSheet(context, i),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 60),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.sm, Space.sm),
          child: Row(
            children: [
              SizedBox(
                width: 64,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: i.active
                      ? Pill(
                          i.severity == Severity.critical ? 'crit' : (i.severity == Severity.warning ? 'warn' : 'info'),
                          tone: severityTone(i.severity),
                          solid: i.severity == Severity.critical,
                        )
                      : const Pill('ok', tone: Tone.success),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      i.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: i.active ? p.text : p.textMuted),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.3),
                    ),
                  ],
                ),
              ),
              if (i.active && !i.acknowledged)
                TextButton(
                  onPressed: () => ref.read(incidentsProvider.notifier).acknowledge(i.id),
                  child: const Text('Ack'),
                )
              else if (i.active)
                const Padding(
                  padding: EdgeInsets.only(right: Space.sm),
                  child: Pill('acked'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Banner for a server page: open incidents, tap for the alerts screen.
class IncidentBanner extends ConsumerWidget {
  const IncidentBanner({super.key, required this.serverId});

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final open = ref.watch(serverIncidentsProvider(serverId));
    if (open.isEmpty) return const SizedBox.shrink();
    final worst = open.first;
    final tone = severityTone(worst.severity);
    return Panel(
      onTap: () => context.push(Routes.serverAlerts(serverId)),
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.md),
      borderColor: tone.color(p).withValues(alpha: 0.5),
      child: Row(
        children: [
          Pill('${open.length} open', tone: tone, solid: worst.severity == Severity.critical),
          const SizedBox(width: Space.md),
          Expanded(
            child: Text(
              open.length == 1 ? worst.title : '${worst.title} +${open.length - 1}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          Icon(Icons.chevron_right_rounded, color: p.textFaint),
        ],
      ),
    );
  }
}

/// App-bar button with the open-incident count.
class AlertsButton extends ConsumerWidget {
  const AlertsButton({super.key, this.serverId});

  final String? serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final open = serverId == null ? ref.watch(activeIncidentsProvider) : ref.watch(serverIncidentsProvider(serverId!));
    final route = serverId == null ? Routes.alerts : Routes.serverAlerts(serverId!);
    return IconButton(
      tooltip: open.isEmpty ? 'Alerts' : 'Alerts · ${open.length} open',
      onPressed: () => context.push(route),
      icon: Badge(
        isLabelVisible: open.isNotEmpty,
        backgroundColor: open.isEmpty ? p.accent : severityTone(open.first.severity).color(p),
        textColor: p.onAccent,
        label: Text(
          '${open.length}',
          style: SlashTheme.mono(size: 10, color: p.onAccent, weight: FontWeight.w700, height: 1),
        ),
        child: const Icon(Icons.notifications_none_rounded),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Rules
// ---------------------------------------------------------------------------

class _RulesSection extends ConsumerWidget {
  const _RulesSection({this.serverId});

  final String? serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rules = ref
        .watch(alertRulesProvider)
        .where((r) => serverId == null || r.serverId == null || r.serverId == serverId)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          'rules',
          trailing: SectionLink('add', onTap: () => showRuleEditor(context, serverId: serverId)),
        ),
        RuledList(
          children: [
            if (rules.isEmpty) ...[
              const _Hint('No rules yet. Start from a preset:'),
              Padding(
                padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.md),
                child: Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  children: [
                    for (final preset in RulePreset.all)
                      ActionChip(
                        label: Text(preset.label),
                        onPressed: () => showRuleEditor(
                          context,
                          rule: preset.rule.copyWith(serverId: serverId),
                          serverId: serverId,
                        ),
                      ),
                  ],
                ),
              ),
            ],
            for (final r in rules) _RuleRow(rule: r),
          ],
        ),
      ],
    );
  }
}

class _RuleRow extends ConsumerWidget {
  const _RuleRow({required this.rule});

  final AlertRule rule;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final now = DateTime.now();
    final scope = rule.serverId == null
        ? (rule.kind == AlertKind.http ? 'from phone' : 'all servers')
        : (servers.where((s) => s.id == rule.serverId).firstOrNull?.name ?? 'removed server');
    final muted = rule.isMuted(now);
    return InkWell(
      onTap: () => showRuleEditor(context, rule: rule),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 60),
        child: Padding(
          padding: const EdgeInsets.only(left: Space.md),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      rule.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: rule.enabled ? p.text : p.textFaint),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Pill(rule.severity.name, tone: severityTone(rule.severity)),
                        const SizedBox(width: 6),
                        if (muted) ...[Pill('muted ${_until(rule.mutedUntil!, now)}'), const SizedBox(width: 6)],
                        Flexible(
                          child: Text(
                            scope,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.3),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Switch(
                value: rule.enabled,
                onChanged: (v) => ref.read(alertRulesProvider.notifier).upsert(rule.copyWith(enabled: v)),
              ),
              PopupMenuButton<String>(
                tooltip: 'Rule actions',
                icon: const Icon(Icons.more_vert_rounded, size: 20),
                onSelected: (v) async {
                  final rules = ref.read(alertRulesProvider.notifier);
                  switch (v) {
                    case 'unmute':
                      await rules.mute(rule.id, null);
                    case 'delete':
                      if (await confirm(
                        context,
                        title: 'Delete rule?',
                        message: rule.title,
                        confirmLabel: 'Delete',
                        destructive: true,
                      )) {
                        await rules.remove(rule.id);
                      }
                    default:
                      final hours = int.parse(v);
                      await rules.mute(rule.id, DateTime.now().add(Duration(hours: hours)));
                  }
                },
                itemBuilder: (_) => [
                  if (muted) const PopupMenuItem(value: 'unmute', child: Text('Unmute')),
                  const PopupMenuItem(value: '1', child: Text('Mute 1 hour')),
                  const PopupMenuItem(value: '8', child: Text('Mute 8 hours')),
                  const PopupMenuItem(value: '24', child: Text('Mute 24 hours')),
                  const PopupMenuDivider(),
                  const PopupMenuItem(value: 'delete', child: Text('Delete')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _until(DateTime until, DateTime now) {
  final d = until.difference(now);
  return d.inHours >= 1 ? '${d.inHours}h' : '${d.inMinutes + 1}m';
}

// ---------------------------------------------------------------------------
// Channels
// ---------------------------------------------------------------------------

class _ChannelsSection extends ConsumerWidget {
  const _ChannelsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final channels = ref.watch(alertChannelsProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('channels', trailing: SectionLink('add', onTap: () => showChannelEditor(context))),
        RuledList(
          children: [
            if (channels.isEmpty)
              const _Hint('Add Slack, Teams, Discord, Telegram, ntfy, PagerDuty or a webhook to get notified.'),
            for (final c in channels)
              InkWell(
                onTap: () => showChannelEditor(context, channel: c),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 56),
                  child: Padding(
                    padding: const EdgeInsets.only(left: Space.md, right: Space.xs),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 84,
                          child: Text(
                            c.type.name.toUpperCase(),
                            style: SlashTheme.label(p, size: 10.5),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            c.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontWeight: FontWeight.w600, color: c.enabled ? p.text : p.textFaint),
                          ),
                        ),
                        Pill('${c.minSeverity.name}+', tone: severityTone(c.minSeverity)),
                        Switch(
                          value: c.enabled,
                          onChanged: (v) async {
                            final ctrl = ref.read(alertChannelsProvider.notifier);
                            await ctrl.upsert((await ctrl.withSecrets(c)).copyWith(enabled: v));
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Watchdog
// ---------------------------------------------------------------------------

class _WatchdogSection extends ConsumerWidget {
  const _WatchdogSection({required this.servers});

  final List<ServerProfile> servers;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('watchdog'),
        RuledList(
          children: [
            const _Hint(
              'Phones cannot check in the background. A watchdog runs on the server every minute '
              'and posts to your channels directly, even when Slash is closed.',
            ),
            if (servers.isEmpty) const _Hint('Add a server first.'),
            for (final s in servers) _WatchdogRow(server: s),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(2, Space.sm, 2, 0),
          child: Text(
            'A server cannot report its own outage. Set a heartbeat URL (e.g. healthchecks.io) so silence '
            'raises an alarm, or add a TCP / endpoint rule checked from another server.',
            style: TextStyle(fontSize: 12, color: p.textFaint, height: 1.4),
          ),
        ),
      ],
    );
  }
}

class _WatchdogRow extends ConsumerWidget {
  const _WatchdogRow({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final record = ref.watch(alertSettingsProvider.select((s) => s.watchdogs[server.id]));
    final maintenance = ref.watch(alertSettingsProvider.select((s) => s.maintenance[server.id]));
    final fingerprint = record == null ? null : ref.watch(watchdogFingerprintProvider(server.id)).value;
    final outdated = record != null && fingerprint != null && fingerprint != record.fingerprint;
    final (label, tone) = record == null
        ? ('not installed', Tone.neutral)
        : outdated
        ? ('update', Tone.warning)
        : ('installed', Tone.success);
    final inMaintenance = maintenance != null && maintenance.isAfter(DateTime.now());
    return InkWell(
      onTap: () => showWatchdogSheet(context, server),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.md),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(server.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                    Text(
                      record == null
                          ? server.endpoint
                          : '${record.scheduler} · since ${timeAgo(record.installedAt)}'
                                '${inMaintenance ? ' · maintenance ${_until(maintenance, DateTime.now())}' : ''}',
                      style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.3),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              Pill(label, tone: tone),
              Icon(Icons.chevron_right_rounded, color: p.textFaint),
            ],
          ),
        ),
      ),
    );
  }
}
