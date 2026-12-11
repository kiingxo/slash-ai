import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ops/audit.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/ssh_service.dart';
import 'container_sheet.dart';
import 'ops_widgets.dart';

enum ServerSection { containers, services, processes }

/// Containers / services / processes switcher with their lists.
class ServerSections extends StatefulWidget {
  const ServerSections({super.key, required this.server, required this.snapshot});

  final ServerProfile server;
  final ServerSnapshot snapshot;

  @override
  State<ServerSections> createState() => _ServerSectionsState();
}

class _ServerSectionsState extends State<ServerSections> {
  ServerSection? _section;
  String _query = '';

  ServerSection get _effective {
    if (_section != null) return _section!;
    final s = widget.snapshot;
    if (s.hasDocker && s.containers.isNotEmpty) return ServerSection.containers;
    if (s.hasSystemd && s.services.isNotEmpty) return ServerSection.services;
    return ServerSection.processes;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    final section = _effective;
    final unhealthy = s.unhealthyContainers.length;
    final failed = s.failedServices.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SegmentedButton<ServerSection>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(
                value: ServerSection.containers,
                label: Text('Containers ${s.containers.length}${unhealthy > 0 ? ' · $unhealthy !' : ''}'),
                icon: const Icon(Icons.view_in_ar_rounded, size: 16),
              ),
              ButtonSegment(
                value: ServerSection.services,
                label: Text('Services ${s.services.length}${failed > 0 ? ' · $failed !' : ''}'),
                icon: const Icon(Icons.settings_suggest_rounded, size: 16),
              ),
              const ButtonSegment(
                value: ServerSection.processes,
                label: Text('Processes'),
                icon: Icon(Icons.memory_rounded, size: 16),
              ),
            ],
            selected: {section},
            onSelectionChanged: (v) => setState(() {
              _section = v.first;
              _query = '';
            }),
          ),
        ),
        const SizedBox(height: Space.md),
        if (section != ServerSection.processes &&
            (section == ServerSection.containers ? s.containers.length : s.services.length) > 8) ...[
          TextField(
            key: ValueKey(section),
            onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.search_rounded, size: 18),
              hintText: 'Filter ${section.name}',
            ),
          ),
          const SizedBox(height: Space.sm),
        ],
        switch (section) {
          ServerSection.containers => _ContainerList(server: widget.server, snapshot: s, query: _query),
          ServerSection.services => _ServiceList(server: widget.server, snapshot: s, query: _query),
          ServerSection.processes => _ProcessList(processes: s.processes),
        },
      ],
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty(this.icon, this.text);

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Panel(
    child: Row(
      children: [
        Icon(icon, color: context.palette.textFaint, size: 20),
        const SizedBox(width: Space.md),
        Expanded(
          child: Text(text, style: TextStyle(color: context.palette.textMuted)),
        ),
      ],
    ),
  );
}

/// Rows inside one bordered panel, separated by hairlines.
class _RowsPanel extends StatelessWidget {
  const _RowsPanel({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Panel(
    padding: EdgeInsets.zero,
    child: Column(
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) Divider(height: 1, color: context.palette.border),
          children[i],
        ],
      ],
    ),
  );
}

// ---------------------------------------------------------------------------
// Containers
// ---------------------------------------------------------------------------

class _ContainerList extends ConsumerWidget {
  const _ContainerList({required this.server, required this.snapshot, required this.query});

  final ServerProfile server;
  final ServerSnapshot snapshot;
  final String query;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!snapshot.hasDocker) return const _Empty(Icons.view_in_ar_outlined, 'Docker is not installed on this server.');
    if (snapshot.containers.isEmpty) return const _Empty(Icons.view_in_ar_outlined, 'No containers.');
    final list = [
      ...snapshot.containers.where((c) => query.isEmpty || '${c.name} ${c.image}'.toLowerCase().contains(query)),
    ]..sort((a, b) => (a.isHealthy ? 1 : 0).compareTo(b.isHealthy ? 1 : 0));
    if (list.isEmpty) return const _Empty(Icons.search_off_rounded, 'No containers match.');
    return _RowsPanel(
      children: [for (final c in list) _ContainerRow(server: server, container: c)],
    );
  }
}

class _ContainerRow extends ConsumerWidget {
  const _ContainerRow({required this.server, required this.container});

  final ServerProfile server;
  final ContainerInfo container;

  Tone get _tone => switch (container.state) {
    'running' => container.isHealthy ? Tone.success : Tone.warning,
    'restarting' => Tone.warning,
    'paused' => Tone.info,
    _ => Tone.danger,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final c = container;
    return InkWell(
      onTap: () => showContainerSheet(context, server, c),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, 0, Space.sm),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          c.name,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Pill(c.state, tone: _tone),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    c.image,
                    style: SlashTheme.mono(size: 11.5, color: p.textMuted),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    [c.status, if (c.ports.isNotEmpty) c.ports].join('  ·  '),
                    style: TextStyle(fontSize: 11.5, color: p.textFaint),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              tooltip: 'Container actions',
              onSelected: (action) {
                if (action == 'logs') {
                  context.go(Routes.logs(server.id, kind: 'container', name: c.name));
                  return;
                }
                runConfirmed(
                  context,
                  ref,
                  server: server,
                  title: '${action[0].toUpperCase()}${action.substring(1)} ${c.name}?',
                  command: () => OpsCommands.container(action, c.name),
                  confirmLabel: '${action[0].toUpperCase()}${action.substring(1)}',
                  destructive: action != 'start',
                );
              },
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: 'logs',
                  child: ListTile(leading: Icon(Icons.subject_rounded), title: Text('Logs'), dense: true),
                ),
                const PopupMenuItem(
                  value: 'restart',
                  child: ListTile(leading: Icon(Icons.restart_alt_rounded), title: Text('Restart'), dense: true),
                ),
                if (c.isRunning)
                  const PopupMenuItem(
                    value: 'stop',
                    child: ListTile(leading: Icon(Icons.stop_rounded), title: Text('Stop'), dense: true),
                  )
                else
                  const PopupMenuItem(
                    value: 'start',
                    child: ListTile(leading: Icon(Icons.play_arrow_rounded), title: Text('Start'), dense: true),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Services
// ---------------------------------------------------------------------------

class _ServiceList extends ConsumerStatefulWidget {
  const _ServiceList({required this.server, required this.snapshot, required this.query});

  final ServerProfile server;
  final ServerSnapshot snapshot;
  final String query;

  @override
  ConsumerState<_ServiceList> createState() => _ServiceListState();
}

class _ServiceListState extends ConsumerState<_ServiceList> {
  static const _initial = 25;
  bool _all = false;

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    if (!s.hasSystemd) return const _Empty(Icons.settings_suggest_outlined, 'systemd is not available on this server.');
    final q = widget.query;
    final list = [...s.services.where((e) => q.isEmpty || '${e.name} ${e.description}'.toLowerCase().contains(q))]
      ..sort((a, b) {
        final f = (a.isFailed ? 0 : 1).compareTo(b.isFailed ? 0 : 1);
        return f != 0 ? f : a.name.compareTo(b.name);
      });
    if (list.isEmpty) return const _Empty(Icons.search_off_rounded, 'No services match.');
    final shown = _all || q.isNotEmpty ? list : list.take(_initial).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _RowsPanel(
          children: [for (final e in shown) _ServiceRow(server: widget.server, service: e)],
        ),
        if (shown.length < list.length)
          TextButton(onPressed: () => setState(() => _all = true), child: Text('Show all ${list.length} services')),
      ],
    );
  }
}

class _ServiceRow extends ConsumerWidget {
  const _ServiceRow({required this.server, required this.service});

  final ServerProfile server;
  final ServiceInfo service;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final e = service;
    final tone = e.isFailed ? Tone.danger : (e.isHealthy ? Tone.success : Tone.neutral);
    return InkWell(
      onTap: () => context.go(Routes.logs(server.id, kind: 'service', name: e.name)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, 0, Space.sm),
        child: Row(
          children: [
            StatusDot(tone: tone, pulse: e.isFailed),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    e.name,
                    style: SlashTheme.mono(size: 12.5, color: p.text, weight: FontWeight.w600),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    '${e.active} (${e.sub})${e.description.isEmpty ? '' : ' · ${e.description}'}',
                    style: TextStyle(fontSize: 11.5, color: e.isFailed ? p.danger : p.textFaint),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              tooltip: 'Service actions',
              onSelected: (action) {
                if (action == 'logs') {
                  context.go(Routes.logs(server.id, kind: 'service', name: e.name));
                  return;
                }
                final verb = '${action[0].toUpperCase()}${action.substring(1)}';
                runConfirmed(
                  context,
                  ref,
                  server: server,
                  title: '$verb ${e.name}?',
                  command: () => OpsCommands.service(action, e.name),
                  confirmLabel: verb,
                  destructive: action != 'start',
                  note: 'Needs passwordless sudo (sudo -n) for ${server.username}.',
                );
              },
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: 'logs',
                  child: ListTile(leading: Icon(Icons.subject_rounded), title: Text('Logs'), dense: true),
                ),
                const PopupMenuItem(
                  value: 'restart',
                  child: ListTile(leading: Icon(Icons.restart_alt_rounded), title: Text('Restart'), dense: true),
                ),
                if (e.isHealthy)
                  const PopupMenuItem(
                    value: 'stop',
                    child: ListTile(leading: Icon(Icons.stop_rounded), title: Text('Stop'), dense: true),
                  )
                else
                  const PopupMenuItem(
                    value: 'start',
                    child: ListTile(leading: Icon(Icons.play_arrow_rounded), title: Text('Start'), dense: true),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------

class _ProcessList extends StatelessWidget {
  const _ProcessList({required this.processes});

  final List<ProcessInfo> processes;

  @override
  Widget build(BuildContext context) {
    if (processes.isEmpty) return const _Empty(Icons.memory_rounded, 'No process data.');
    final p = context.palette;
    final head = TextStyle(fontSize: 11, color: p.textFaint, fontWeight: FontWeight.w600, letterSpacing: 0.5);
    Widget row(String pid, String cmd, String cpu, String mem, {TextStyle? style, double? cpuValue}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 7),
      child: Row(
        children: [
          SizedBox(width: 64, child: Text(pid, style: style)),
          Expanded(
            child: Text(cmd, style: style, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          SizedBox(
            width: 60,
            child: Text(
              cpu,
              textAlign: TextAlign.right,
              style: cpuValue == null ? style : style?.copyWith(color: percentColor(p, cpuValue, warn: 50, danger: 85)),
            ),
          ),
          SizedBox(
            width: 60,
            child: Text(mem, textAlign: TextAlign.right, style: style),
          ),
        ],
      ),
    );
    final mono = SlashTheme.mono(size: 12, color: p.text);
    return _RowsPanel(
      children: [
        row('PID', 'COMMAND', 'CPU%', 'MEM%', style: head),
        for (final pr in processes)
          row(
            '${pr.pid}',
            pr.command,
            pr.cpu.toStringAsFixed(1),
            pr.memory.toStringAsFixed(1),
            style: mono,
            cpuValue: pr.cpu,
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Run command sheet
// ---------------------------------------------------------------------------

Future<void> showRunCommandSheet(BuildContext context, ServerProfile server) => showOpsSheet<void>(
  context,
  title: 'Run on ${server.name}',
  builder: (_) => _RunCommand(server: server),
);

class _RunCommand extends ConsumerStatefulWidget {
  const _RunCommand({required this.server});

  final ServerProfile server;

  @override
  ConsumerState<_RunCommand> createState() => _RunCommandState();
}

class _RunCommandState extends ConsumerState<_RunCommand> {
  final _command = TextEditingController();
  bool _running = false;
  CommandResult? _result;
  String? _error;

  @override
  void dispose() {
    _command.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final cmd = _command.text.trim();
    if (cmd.isEmpty || _running) return;
    setState(() {
      _running = true;
      _error = null;
      _result = null;
    });
    await ref.read(recentCommandsProvider.notifier).add(cmd);
    try {
      final conn = await ref.read(sshPoolProvider).connect(widget.server.id);
      final r = await conn.run(cmd);
      ref.read(auditLogProvider.notifier).record(
        serverId: widget.server.id,
        serverName: widget.server.name,
        source: AuditSource.manual,
        command: cmd,
        exitCode: r.exitCode,
        elapsed: r.elapsed,
      );
      if (mounted) setState(() => _result = r);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final recent = ref.watch(recentCommandsProvider);
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.lg),
      children: [
        TextField(
          controller: _command,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.go,
          onSubmitted: (_) => _run(),
          style: SlashTheme.mono(size: 13, color: p.text),
          decoration: InputDecoration(
            prefixText: '\$ ',
            prefixStyle: SlashTheme.mono(size: 13, color: p.accent),
            hintText: 'df -h',
            suffixIcon: _running
                ? const Padding(
                    padding: EdgeInsets.all(14),
                    child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : IconButton(
                    tooltip: 'Run',
                    onPressed: _run,
                    icon: Icon(Icons.play_arrow_rounded, color: p.accent),
                  ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'Runs as ${widget.server.username} in a non-interactive shell (2 min timeout). Use the terminal for interactive programs.',
          style: TextStyle(fontSize: 11.5, color: p.textFaint),
        ),
        if (recent.isNotEmpty && _result == null && _error == null && !_running) ...[
          const SizedBox(height: Space.lg),
          const SectionHeader('Recent', padding: EdgeInsets.zero),
          const SizedBox(height: Space.sm),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final c in recent)
                InputChip(
                  label: Text(c, style: SlashTheme.mono(size: 11.5, color: p.textMuted)),
                  onPressed: () => _command.text = c,
                  onDeleted: () => ref.read(recentCommandsProvider.notifier).remove(c),
                  deleteIconColor: p.textFaint,
                ),
            ],
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: Space.lg),
          Panel(
            borderColor: p.danger.withValues(alpha: 0.4),
            padding: const EdgeInsets.all(Space.md),
            child: SelectableText(_error!, style: TextStyle(color: p.danger, fontSize: 13)),
          ),
        ],
        if (_result != null) ...[const SizedBox(height: Space.lg), CommandOutput(result: _result!, maxHeight: 360)],
      ],
    );
  }
}
