import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/containers.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/ssh_service.dart';
import 'env_editor.dart';
import 'ops_widgets.dart';

typedef ContainerKey = ({String serverId, String name});

final containerDetailProvider = FutureProvider.autoDispose.family<ContainerDetail, ContainerKey>((ref, k) async {
  final conn = await ref.read(sshPoolProvider).connect(k.serverId);
  final r = await conn.run(inspectCommand(k.name), timeout: const Duration(seconds: 30));
  if (!r.ok) throw SshException(r.stderr.trim().isEmpty ? 'docker inspect failed' : r.stderr.trim());
  return parseInspect(r.stdout);
});

Future<void> showContainerSheet(BuildContext context, ServerProfile server, ContainerInfo container) =>
    showOpsSheet<void>(
      context,
      title: container.name,
      builder: (_) => SheetBody(child: _ContainerSheet(server: server, container: container)),
    );

class _ContainerSheet extends ConsumerStatefulWidget {
  const _ContainerSheet({required this.server, required this.container});

  final ServerProfile server;
  final ContainerInfo container;

  @override
  ConsumerState<_ContainerSheet> createState() => _ContainerSheetState();
}

class _ContainerSheetState extends ConsumerState<_ContainerSheet> {
  var _showValues = false;

  ContainerKey get _key => (serverId: widget.server.id, name: widget.container.name);

  Future<void> _act(String action) async {
    final c = widget.container;
    final label = '${action[0].toUpperCase()}${action.substring(1)}';
    final r = await runConfirmed(
      context,
      ref,
      server: widget.server,
      title: '$label ${c.name}?',
      command: () => OpsCommands.container(action, c.name),
      confirmLabel: label,
      destructive: action != 'start',
    );
    if (r != null && mounted) ref.invalidate(containerDetailProvider(_key));
  }

  Future<void> _redeploy(ContainerDetail d) async {
    final r = await runConfirmed(
      context,
      ref,
      server: widget.server,
      title: 'Redeploy ${d.composeService}?',
      command: () => redeployCommand(d),
      confirmLabel: 'Redeploy',
      destructive: true,
      note: 'Pulls the newest image for this service and recreates it. Other services in ${d.composeProject} keep running.',
      timeout: const Duration(minutes: 10),
    );
    if (r != null && mounted) ref.invalidate(containerDetailProvider(_key));
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final c = widget.container;
    final detail = ref.watch(containerDetailProvider(_key));
    final d = detail.value;
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.only(top: Space.lg, bottom: Space.sm),
      child: Text(text.toUpperCase(), style: SlashTheme.mono(size: 11, color: p.textFaint)),
    );
    Widget fact(String k, String v) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 84, child: Text(k, style: TextStyle(fontSize: 12.5, color: p.textFaint))),
          Expanded(child: SelectableText(v, style: SlashTheme.mono(size: 12, color: p.text))),
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Pill(c.state, tone: c.isHealthy ? Tone.success : (c.isRunning ? Tone.warning : Tone.danger)),
            const SizedBox(width: Space.sm),
            Expanded(
              child: Text(
                c.status,
                style: TextStyle(fontSize: 12.5, color: p.textMuted),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: Space.md),
        Wrap(
          spacing: Space.sm,
          runSpacing: Space.sm,
          children: [
            OutlinedButton.icon(
              onPressed: () {
                Navigator.pop(context);
                context.go(Routes.logs(widget.server.id, kind: 'container', name: c.name));
              },
              icon: const Icon(Icons.subject_rounded, size: 18),
              label: const Text('Logs'),
            ),
            OutlinedButton.icon(
              onPressed: () => _act('restart'),
              icon: const Icon(Icons.restart_alt_rounded, size: 18),
              label: const Text('Restart'),
            ),
            if (c.isRunning)
              OutlinedButton.icon(
                onPressed: () => _act('stop'),
                icon: const Icon(Icons.stop_rounded, size: 18),
                label: const Text('Stop'),
              )
            else
              OutlinedButton.icon(
                onPressed: () => _act('start'),
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: const Text('Start'),
              ),
            if (d != null && d.canRedeploy)
              FilledButton.icon(
                onPressed: () => _redeploy(d),
                icon: const Icon(Icons.rocket_launch_rounded, size: 18),
                label: const Text('Redeploy'),
              ),
            if (d != null && d.canRedeploy)
              OutlinedButton.icon(
                onPressed: () async {
                  await showEnvEditor(context, widget.server, d);
                  if (mounted) ref.invalidate(containerDetailProvider(_key));
                },
                icon: const Icon(Icons.edit_note_rounded, size: 18),
                label: const Text('Edit .env'),
              ),
          ],
        ),
        heading('Container'),
        fact('image', c.image),
        if (c.ports.isNotEmpty) fact('ports', c.ports),
        if (d?.startedAt != null) fact('started', timeAgo(d!.startedAt!)),
        if (d != null && d.restartCount > 0) fact('restarts', '${d.restartCount}'),
        ...detail.when(
          loading: () => [
            const Padding(padding: EdgeInsets.only(top: Space.lg), child: LinearProgressIndicator(minHeight: 1)),
          ],
          error: (e, _) => [
            const SizedBox(height: Space.md),
            Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
          ],
          data: (d) => [
            if (d.canRedeploy) ...[
              heading('Compose'),
              fact('project', d.composeProject!),
              fact('service', d.composeService!),
              fact('folder', d.workingDir!),
            ] else ...[
              const SizedBox(height: Space.md),
              Text(
                'Not started by Docker Compose, so it can be restarted but not redeployed from here.',
                style: TextStyle(fontSize: 12, color: p.textFaint),
              ),
            ],
            if (d.mounts.isNotEmpty) ...[
              heading('Volumes'),
              for (final m in d.mounts) fact(m.value, m.key),
            ],
            if (d.env.isNotEmpty) ...[
              Row(
                children: [
                  Expanded(child: heading('Environment · ${d.env.length}')),
                  TextButton(
                    onPressed: () => setState(() => _showValues = !_showValues),
                    child: Text(_showValues ? 'Hide values' : 'Show values'),
                  ),
                ],
              ),
              for (final e in d.env)
                InkWell(
                  onLongPress: () {
                    Clipboard.setData(ClipboardData(text: '${e.key}=${e.value}'));
                    showToast(context, 'Copied ${e.key}');
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: e.key, style: SlashTheme.mono(size: 12, color: p.text)),
                          TextSpan(
                            text: '  ${_showValues ? e.value : '••••••'}',
                            style: SlashTheme.mono(size: 12, color: p.textMuted),
                          ),
                        ],
                      ),
                      maxLines: _showValues ? 4 : 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              const SizedBox(height: Space.xs),
              Text(
                d.canRedeploy
                    ? 'Long-press a line to copy it. Edit .env to change values; ones set in the compose file change there.'
                    : 'Long-press a line to copy it.',
                style: TextStyle(fontSize: 11.5, color: p.textFaint),
              ),
            ],
          ],
        ),
      ],
    );
  }
}
