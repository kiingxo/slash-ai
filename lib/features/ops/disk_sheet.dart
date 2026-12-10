import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/disk_usage.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/parsers.dart' show shellQuote;
import 'ops_widgets.dart';

final diskReportProvider = FutureProvider.autoDispose.family<DiskReport, String>((ref, serverId) async {
  final conn = await ref.read(sshPoolProvider).connect(serverId);
  final r = await conn.run('sh -c ${shellQuote(diskScript)}', timeout: const Duration(minutes: 3));
  return parseDisk(r.stdout);
});

Future<void> showDiskSheet(BuildContext context, ServerProfile server) => showOpsSheet<void>(
  context,
  title: 'Disk · ${server.name}',
  builder: (_) => SheetBody(child: _DiskSheet(server: server)),
);

class _DiskSheet extends ConsumerWidget {
  const _DiskSheet({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    return ref
        .watch(diskReportProvider(server.id))
        .when(
          loading: () => Padding(
            padding: const EdgeInsets.symmetric(vertical: Space.xl),
            child: Column(
              children: [
                const LinearProgressIndicator(minHeight: 1),
                const SizedBox(height: Space.md),
                Text('Measuring directories… large disks take a minute.', style: TextStyle(color: p.textMuted)),
              ],
            ),
          ),
          error: (e, _) => Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
          data: (r) {
            final biggest = r.dirs.isEmpty ? 1 : r.dirs.first.bytes;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final m in r.mounts)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(m.mount, style: SlashTheme.mono(size: 13, color: p.text)),
                            const Spacer(),
                            Text(
                              '${formatBytes(m.used)} / ${formatBytes(m.size)} · ${(m.pct * 100).round()}%',
                              style: SlashTheme.mono(size: 12, color: m.pct > 0.9 ? p.danger : p.textMuted),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        ClipRRect(
                          borderRadius: const BorderRadius.all(Radius.circular(2)),
                          child: LinearProgressIndicator(
                            value: m.pct,
                            minHeight: 5,
                            backgroundColor: p.raised,
                            color: m.pct > 0.9 ? p.danger : (m.pct > 0.75 ? p.warning : p.accent),
                          ),
                        ),
                        if ((m.inodePct ?? 0) > 80)
                          Text(
                            'Inodes ${m.inodePct}% used — millions of small files',
                            style: TextStyle(color: p.warning, fontSize: 12),
                          ),
                      ],
                    ),
                  ),
                if (r.reclaim.isNotEmpty) ...[
                  SectionHeader(
                    'reclaimable',
                    accent: true,
                    trailing: Text(
                      '~${formatBytes(r.reclaimableSafe)} safely',
                      style: SlashTheme.mono(size: 11.5, color: p.success),
                    ),
                  ),
                  for (final x in r.reclaim)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(x.title),
                      subtitle: Text(
                        [x.note, x.command].where((s) => s.isNotEmpty).join('\n'),
                        style: TextStyle(color: p.textMuted, fontSize: 12),
                      ),
                      trailing: TextButton(
                        onPressed: () async {
                          final res = await runConfirmed(
                            context,
                            ref,
                            server: server,
                            title: 'Free ${formatBytes(x.bytes)}?',
                            command: () => x.command,
                            confirmLabel: x.safe ? 'Clean up' : 'Run anyway',
                            destructive: !x.safe,
                            note: x.note.isEmpty ? null : x.note,
                          );
                          if (res != null) ref.invalidate(diskReportProvider(server.id));
                        },
                        child: Text(
                          formatBytes(x.bytes),
                          style: SlashTheme.mono(size: 12, color: x.safe ? p.accent : p.warning),
                        ),
                      ),
                    ),
                ],
                if (r.dirs.isNotEmpty) ...[
                  const SectionHeader('where it goes'),
                  for (final d in r.dirs)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 5,
                            child: Text(
                              d.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: SlashTheme.mono(size: 12, color: p.text),
                            ),
                          ),
                          Expanded(
                            flex: 3,
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: FractionallySizedBox(
                                widthFactor: (d.bytes / biggest).clamp(0.02, 1),
                                child: Container(
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color: p.accent.withValues(alpha: 0.7),
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 64,
                            child: Text(
                              formatBytes(d.bytes),
                              textAlign: TextAlign.right,
                              style: SlashTheme.mono(size: 11.5, color: p.textMuted),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
                if (r.files.isNotEmpty) ...[
                  const SectionHeader('largest files'),
                  for (final f in r.files)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              f.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: SlashTheme.mono(size: 11.5, color: p.text),
                            ),
                          ),
                          Text(formatBytes(f.bytes), style: SlashTheme.mono(size: 11.5, color: p.textMuted)),
                        ],
                      ),
                    ),
                ],
              ],
            );
          },
        );
  }
}
