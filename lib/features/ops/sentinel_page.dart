import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/alerts/alert_models.dart';
import '../../ops/alerts/alerts_state.dart';
import '../../ops/ops_state.dart';
import '../../ops/slashd/sentinel.dart';
import '../../ops/slashd/sentinel_state.dart';
import '../../ops/slashd/slashd_state.dart';
import '../agent/agent_state.dart';
import '../agent/env_picker.dart';
import '../shell/page_scaffold.dart';
import 'native/slashd_panel.dart';

/// Sensible first rules, all of which the sentinel can evaluate on the box.
const starterRules = [
  AlertRule(id: '', kind: AlertKind.disk, target: '/', threshold: 85),
  AlertRule(id: '', kind: AlertKind.cpu, threshold: 90, forMinutes: 5),
  AlertRule(id: '', kind: AlertKind.memory, threshold: 90, forMinutes: 5),
];

/// The server watching itself: rules evaluated on the box every 10 s,
/// alerts sent from the box, and an AI diagnosis attached to each incident.
class SentinelPage extends ConsumerWidget {
  const SentinelPage({super.key, required this.serverId});

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final server = ref.watch(serversProvider).where((s) => s.id == serverId).firstOrNull;
    if (server == null) return const PageScaffold(title: 'Sentinel', showBack: true, body: SizedBox());
    final pad = context.isCompact ? Space.md : Space.lg;
    final handle = ref.watch(slashdProvider(serverId));
    return PageScaffold(
      title: 'Sentinel',
      subtitle: '${server.name} watches itself, even with this phone off',
      showBack: true,
      actions: [
        IconButton(
          tooltip: 'Refresh',
          onPressed: () {
            ref.invalidate(sentinelStatusProvider(serverId));
            ref.invalidate(sentinelIncidentsProvider(serverId));
          },
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      body: handle.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Padding(
          padding: EdgeInsets.all(pad),
          child: Text('$e', style: TextStyle(color: p.danger)),
        ),
        data: (h) => h == null || !h.supports('sentinel.status')
            ? EmptyState(
                icon: Icons.radar_rounded,
                title: h == null ? 'slashd isn’t on this server yet' : 'slashd ${h.hello.version} is too old',
                message: 'The sentinel runs inside slashd, a small daemon that opens no ports.',
                action: SlashdInstallButton(server: server, label: h == null ? 'Install slashd' : 'Update slashd'),
              )
            : ListView(
                padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
                children: [
                  _StatusCard(serverId: serverId),
                  _IncidentsSection(serverId: serverId),
                  SentinelMcpSection(serverId: serverId),
                ],
              ),
      ),
    );
  }
}

class _StatusCard extends ConsumerStatefulWidget {
  const _StatusCard({required this.serverId});

  final String serverId;

  @override
  ConsumerState<_StatusCard> createState() => _StatusCardState();
}

class _StatusCardState extends ConsumerState<_StatusCard> {
  bool _busy = false;
  bool? _withAi;

  SentinelService get _svc => ref.read(sentinelServiceProvider(widget.serverId));

  Future<void> _do(String done, Future<Object?> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
      if (mounted) showToast(context, done, tone: Tone.success);
    } on Object catch (e) {
      if (mounted) showToast(context, '$e'.replaceFirst('Bad state: ', ''), tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _busy = false);
      ref.invalidate(sentinelStatusProvider(widget.serverId));
    }
  }

  Future<void> _push(bool withAi) async {
    if (withAi) {
      final label = _svc.aiLabel;
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Give the server your AI key?'),
          content: Text(
            'The sentinel will call $label from the server to diagnose incidents. The key is written to '
            '~/.slash/ai.key with mode 600, readable only by the SSH user. Anyone with root on the box could read it, '
            'so prefer a key with a spend limit. The sentinel only reads (allowlisted commands, no shell, secrets redacted) '
            'and never changes the system. Turning AI off deletes the key from the server.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Send key')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _do('Sentinel is live on the server', () => _svc.push(withAi: withAi));
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final status = ref.watch(sentinelStatusProvider(widget.serverId));
    final channels = ref.watch(alertChannelsProvider);
    final rules = ref.watch(alertRulesProvider);
    final watchdog = ref.watch(alertSettingsProvider).watchdogs.containsKey(widget.serverId);
    final aiLabel = _svc.aiLabel;
    return status.when(
      loading: () => const LinearProgressIndicator(minHeight: 1),
      error: (e, _) => Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
      data: (s) {
        final withAi = _withAi ?? (s.configured ? s.aiOn : aiLabel != null);
        final tone = !s.configured
            ? Tone.neutral
            : s.errors.isNotEmpty
            ? Tone.danger
            : s.running
            ? (s.openIncidents > 0 ? Tone.warning : Tone.success)
            : Tone.warning;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.surface,
                border: Border.all(color: p.border),
                borderRadius: const BorderRadius.all(Radii.lg),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      StatusDot(tone: tone, pulse: s.running && s.configured),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          !s.configured
                              ? 'Not watching yet'
                              : !s.daemonRunning
                              ? 'Daemon stopped'
                              : s.running
                              ? (s.openIncidents == 0 ? 'Watching · all clear' : 'Watching · ${s.openIncidents} open')
                              : 'Starting…',
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                        ),
                      ),
                      if (s.configured)
                        Pill(s.aiOn ? 'AI diagnosis on' : 'AI off', tone: s.aiOn ? Tone.accent : Tone.neutral),
                    ],
                  ),
                  if (s.configured && s.lastEvaluation != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, left: 20),
                      child: Text(
                        'last check ${timeAgo(s.lastEvaluation!)} · every 10 s',
                        style: SlashTheme.mono(size: 11, color: p.textFaint),
                      ),
                    ),
                  for (final e in s.errors)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(e, style: SlashTheme.mono(size: 11.5, color: p.danger)),
                    ),
                  for (final w in s.warnings)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(w, style: TextStyle(fontSize: 12, color: p.warning)),
                    ),
                  if (s.rules.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    for (final r in s.rules)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          children: [
                            StatusDot(
                              tone: switch (r.state) {
                                'firing' => Tone.danger,
                                'pending' => Tone.warning,
                                'error' => Tone.warning,
                                'ok' => Tone.success,
                                _ => Tone.neutral,
                              },
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: Text(r.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                            Flexible(
                              child: Text(
                                r.error ?? (r.firing.isNotEmpty ? r.firing.join(', ') : r.observation),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: SlashTheme.mono(size: 11, color: r.error != null ? p.warning : p.textFaint),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: Space.md),
            Text(
              'Push sends ${rules.length} rule${rules.length == 1 ? '' : 's'} and '
              '${channels.length} channel${channels.length == 1 ? '' : 's'} to the server.',
              style: SlashTheme.mono(size: 11.5, color: p.textFaint),
            ),
            if (rules.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: OutlinedButton.icon(
                  onPressed: () async {
                    final notifier = ref.read(alertRulesProvider.notifier);
                    for (final r in starterRules) {
                      await notifier.upsert(r);
                    }
                  },
                  icon: const Icon(Icons.playlist_add_rounded),
                  label: const Text('Add starter rules: disk, CPU, memory'),
                ),
              ),
            if (channels.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: TextButton(
                  onPressed: () => context.push(Routes.alerts),
                  child: const Text('Add a Slack, Teams or other channel so alerts reach you'),
                ),
              ),
            for (final skip in sentinelSkipped(rules, widget.serverId))
              Text('· $skip', style: TextStyle(color: p.textFaint, fontSize: 12)),
            const SizedBox(height: 6),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: withAi && aiLabel != null,
              onChanged: aiLabel == null ? null : (v) => setState(() => _withAi = v),
              title: const Text('Diagnose incidents with AI'),
              subtitle: Text(
                aiLabel == null
                    ? 'Add an Anthropic or OpenAI-compatible key in Settings first'
                    : 'Uses $aiLabel from the server, read-only',
                style: TextStyle(color: p.textMuted, fontSize: 12),
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : () => _push(withAi && aiLabel != null),
                    icon: _busy
                        ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.upload_rounded),
                    label: Text(s.configured ? 'Push changes' : 'Start watching'),
                  ),
                ),
                const SizedBox(width: Space.sm),
                OutlinedButton.icon(
                  onPressed: _busy || !s.configured
                      ? null
                      : () => _do(
                          channels.isEmpty
                              ? 'Test incident recorded below. Add a channel to be notified.'
                              : 'Test sent. Check your channels.',
                          () => _svc.test(ai: s.aiOn),
                        ),
                  icon: const Icon(Icons.notifications_active_outlined),
                  label: const Text('Test'),
                ),
              ],
            ),
            if (watchdog && s.configured && s.running)
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: p.warning.withValues(alpha: 0.08),
                    borderRadius: const BorderRadius.all(Radii.md),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'The older shell watchdog also runs here, so you may get each alert twice.',
                          style: TextStyle(fontSize: 12.5, color: p.text),
                        ),
                      ),
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _do(
                                'Shell watchdog removed',
                                () => ref.read(watchdogControllerProvider).uninstall(widget.serverId),
                              ),
                        child: const Text('Remove it'),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _IncidentsSection extends ConsumerWidget {
  const _IncidentsSection({required this.serverId});

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final incidents = ref.watch(sentinelIncidentsProvider(serverId));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('incidents on the server'),
        incidents.when(
          loading: () => const LinearProgressIndicator(minHeight: 1),
          error: (e, _) => Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
          data: (list) => list.isEmpty
              ? Text(
                  'Nothing yet. When a rule fires, the incident and its diagnosis land here.',
                  style: TextStyle(color: p.textFaint),
                )
              : Column(
                  children: [for (final i in list.take(30)) _IncidentCard(serverId: serverId, incident: i)],
                ),
        ),
      ],
    );
  }
}

class _IncidentCard extends ConsumerStatefulWidget {
  const _IncidentCard({required this.serverId, required this.incident});

  final String serverId;
  final SentinelIncident incident;

  @override
  ConsumerState<_IncidentCard> createState() => _IncidentCardState();
}

class _IncidentCardState extends ConsumerState<_IncidentCard> {
  bool _expanded = false;
  bool _busy = false;

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _handToAgent() {
    final i = widget.incident;
    final id = startAgent(
      ref,
      mode: AgentMode.ops,
      target: serverTarget(widget.serverId),
      prompt:
          'The server sentinel opened this incident:\n\n```\n${i.report}\n```\n\n'
          'Confirm the diagnosis with your own checks. If a fix is warranted, propose it, explain the risk, '
          'and apply it only with my approval.',
    );
    context.go(Routes.agentSession(id));
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final i = widget.incident;
    final inv = i.investigation;
    final fix = inv?.fix;
    final tone = !i.open
        ? Tone.neutral
        : i.severity.index >= 2
        ? Tone.danger
        : Tone.warning;
    return Container(
      margin: const EdgeInsets.only(bottom: Space.sm),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: i.open && !i.acknowledged ? p.danger.withValues(alpha: 0.5) : p.border),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: InkWell(
        borderRadius: const BorderRadius.all(Radii.lg),
        onTap: () => setState(() => _expanded = !_expanded),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  StatusDot(tone: tone, pulse: i.open && !i.acknowledged),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(i.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  if (i.test) const Pill('test', tone: Tone.info),
                  if (i.acknowledged) const Pill('acked', tone: Tone.neutral),
                  if (!i.open) const Pill('resolved', tone: Tone.success),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${timeAgo(i.firedAt)}${i.events > 1 ? ' · ${i.events} events' : ''}'
                '${i.suppressed != null ? ' · quiet (${i.suppressed})' : ''}'
                '${i.deliveries.isEmpty ? '' : ' · sent to ${i.deliveries.where((d) => d.ok).length}/${i.deliveries.length}'}',
                style: SlashTheme.mono(size: 11, color: p.textFaint),
              ),
              if (i.detail.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(i.detail, style: TextStyle(color: p.textMuted, fontSize: 13)),
              ],
              if (inv != null) ...[
                const SizedBox(height: 8),
                if (inv.busy)
                  Row(
                    children: [
                      const SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.5)),
                      const SizedBox(width: 8),
                      Text('Investigating on the server…', style: TextStyle(color: p.accent, fontSize: 12.5)),
                    ],
                  )
                else if (inv.done)
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: p.accent.withValues(alpha: 0.07),
                      borderRadius: const BorderRadius.all(Radii.md),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.auto_awesome_rounded, size: 14, color: p.accent),
                            const SizedBox(width: 6),
                            Text(
                              'diagnosis${inv.confidence == null ? '' : ' · ${(inv.confidence! * 100).round()}% sure'}',
                              style: SlashTheme.mono(size: 11, color: p.accent),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(inv.summary, style: const TextStyle(height: 1.4)),
                        if (_expanded) ...[
                          if (inv.likelyCause.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text('Likely cause', style: SlashTheme.label(p, size: 10.5)),
                            Text(inv.likelyCause, style: TextStyle(color: p.textMuted, height: 1.4)),
                          ],
                          if (inv.evidence.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text('Evidence', style: SlashTheme.label(p, size: 10.5)),
                            for (final e in inv.evidence)
                              Text('· $e', style: SlashTheme.mono(size: 11.5, color: p.textMuted, height: 1.45)),
                          ],
                          if (fix != null) ...[
                            const SizedBox(height: 8),
                            Text('Suggested fix · ${fix.risk} risk', style: SlashTheme.label(p, size: 10.5)),
                            Text(fix.description, style: TextStyle(color: p.textMuted, height: 1.4)),
                            for (final c in fix.commands)
                              Text('\$ $c', style: SlashTheme.mono(size: 11.5, color: p.text, height: 1.5)),
                          ],
                        ],
                      ],
                    ),
                  )
                else if (inv.status == 'failed' || inv.status == 'skipped')
                  Text('No diagnosis: ${inv.error ?? inv.status}', style: TextStyle(color: p.textFaint, fontSize: 12)),
              ],
              if (_expanded) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (i.open && !i.acknowledged)
                      OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () => _run(() => ref.read(sentinelIncidentsProvider(widget.serverId).notifier).ack(i.id)),
                        child: const Text('Acknowledge'),
                      ),
                    OutlinedButton.icon(
                      onPressed: _busy || (inv?.busy ?? false)
                          ? null
                          : () => _run(
                              () => ref.read(sentinelIncidentsProvider(widget.serverId).notifier).investigate(i.id),
                            ),
                      icon: _busy
                          ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.5))
                          : const Icon(Icons.manage_search_rounded, size: 18),
                      label: Text(inv?.done ?? false ? 'Re-investigate' : 'Investigate'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _handToAgent,
                      icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                      label: const Text('Hand to agent'),
                    ),
                    IconButton(
                      tooltip: 'Copy report',
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: i.report));
                        showToast(context, 'Copied');
                      },
                      icon: const Icon(Icons.copy_rounded, size: 18),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Setup for coding agents that use this server as tools. Folded by default.
class SentinelMcpSection extends ConsumerStatefulWidget {
  const SentinelMcpSection({super.key, required this.serverId});

  final String serverId;

  @override
  ConsumerState<SentinelMcpSection> createState() => _SentinelMcpSectionState();
}

class _SentinelMcpSectionState extends ConsumerState<SentinelMcpSection> {
  bool _writes = false;
  bool _exec = false;
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final s = ref.watch(serversProvider).firstWhere((s) => s.id == widget.serverId);
    final cmds = mcpSetupCommands(user: s.username, host: s.host, port: s.port, allowWrites: _writes, allowExec: _exec);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('coding agents'),
        InkWell(
          borderRadius: const BorderRadius.all(Radii.md),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                Icon(Icons.terminal_rounded, size: 18, color: p.textMuted),
                const SizedBox(width: 10),
                const Expanded(child: Text('Give Claude Code, Codex or Gemini CLI this server as tools')),
                Icon(_open ? Icons.expand_less_rounded : Icons.expand_more_rounded, color: p.textFaint),
              ],
            ),
          ),
        ),
        if (_open) ...[
          Text(
            'Run one of these on your laptop. Claude Code, Codex or Gemini CLI then get this server as tools over SSH: '
            'overview, metrics, logs, incidents and file reads. Read-only unless you allow more. '
            'Your laptop needs key-based SSH to this server, since the agent cannot type a password.',
            style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.4),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            children: [
              FilterChip(
                label: const Text('allow file writes'),
                selected: _writes,
                onSelected: (v) => setState(() => _writes = v),
              ),
              FilterChip(
                label: const Text('allow commands'),
                selected: _exec,
                onSelected: (v) => setState(() => _exec = v),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final e in cmds.entries)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              decoration: BoxDecoration(
                color: p.surface,
                border: Border.all(color: p.border),
                borderRadius: const BorderRadius.all(Radii.md),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(e.key, style: SlashTheme.label(p, size: 10.5)),
                        const SizedBox(height: 4),
                        SelectableText(e.value, style: SlashTheme.mono(size: 11.5, color: p.text, height: 1.4)),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: e.value));
                      showToast(context, 'Copied. Paste it in a terminal on your laptop.');
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                  ),
                ],
              ),
            ),
          if (_exec)
            Text(
              'With commands allowed, the coding agent can run anything this SSH user can. Use it on servers you would '
              'hand a shell to.',
              style: TextStyle(color: p.warning, fontSize: 12),
            ),
        ],
      ],
    );
  }
}
