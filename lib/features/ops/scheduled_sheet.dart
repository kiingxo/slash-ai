import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/parsers.dart' show shellQuote;
import '../../ops/scheduled.dart';
import '../agent/agent_state.dart';
import '../agent/env_picker.dart';
import 'ops_widgets.dart';

final scheduledProvider = FutureProvider.autoDispose.family<List<ScheduledJob>, String>((ref, serverId) async {
  final conn = await ref.read(sshPoolProvider).connect(serverId);
  final r = await conn.run('sh -c ${shellQuote(scheduledScript)}', timeout: const Duration(seconds: 60));
  return parseScheduled(r.stdout);
});

Future<void> showScheduledSheet(BuildContext context, ServerProfile server) => showOpsSheet<void>(
  context,
  title: 'Scheduled jobs · ${server.name}',
  builder: (_) => SheetBody(child: _ScheduledSheet(server: server)),
);

class _ScheduledSheet extends ConsumerWidget {
  const _ScheduledSheet({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    return ref
        .watch(scheduledProvider(server.id))
        .when(
          loading: () => const Padding(
            padding: EdgeInsets.symmetric(vertical: Space.xl),
            child: LinearProgressIndicator(minHeight: 1),
          ),
          error: (e, _) => Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
          data: (jobs) {
            if (jobs.isEmpty) {
              return Text('No cron jobs or systemd timers found.', style: TextStyle(color: p.textMuted));
            }
            final failed = jobs.where((j) => j.failed).toList();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  failed.isEmpty
                      ? '${jobs.length} jobs. Every timer’s last run succeeded.'
                      : '${failed.length} job${failed.length == 1 ? '' : 's'} failed on the last run.',
                  style: TextStyle(
                    color: failed.isEmpty ? p.textMuted : p.danger,
                    fontWeight: failed.isEmpty ? null : FontWeight.w600,
                  ),
                ),
                if (failed.isNotEmpty) ...[
                  const SizedBox(height: Space.sm),
                  OutlinedButton.icon(
                    onPressed: () {
                      final list = failed
                          .map((j) => '- ${j.command} (${j.status ?? 'failed'}, last run ${j.last ?? 'unknown'})')
                          .join('\n');
                      final id = startAgent(
                        ref,
                        mode: AgentMode.ops,
                        target: serverTarget(server.id),
                        prompt:
                            'These scheduled jobs failed on their last run:\n$list\n\nFind out why from their journal/logs and tell me the cause and the fix. Do not change anything yet.',
                      );
                      Navigator.of(context).pop();
                      context.go(Routes.agentSession(id));
                    },
                    icon: const Icon(Icons.search_rounded, size: 18),
                    label: const Text('Investigate failures'),
                  ),
                ],
                const SizedBox(height: Space.sm),
                for (final j in jobs)
                  Container(
                    margin: const EdgeInsets.only(top: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      border: Border.all(color: j.failed ? p.danger : p.border),
                      borderRadius: const BorderRadius.all(Radii.md),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Pill(j.isTimer ? 'timer' : 'cron', tone: j.failed ? Tone.danger : Tone.neutral),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                j.isTimer ? j.schedule : describeCron(j.schedule),
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            if (j.user != null) Text(j.user!, style: SlashTheme.mono(size: 11, color: p.textFaint)),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          j.command,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: SlashTheme.mono(size: 11.5, color: p.text),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          [
                            j.source,
                            if (!j.isTimer) j.schedule,
                            if (j.last != null) 'last ${j.last}',
                            if (j.next != null) 'next ${j.next}',
                            if (j.failed) j.status ?? 'failed',
                          ].join(' · '),
                          style: SlashTheme.mono(size: 10.5, color: j.failed ? p.danger : p.textFaint),
                        ),
                      ],
                    ),
                  ),
              ],
            );
          },
        );
  }
}
