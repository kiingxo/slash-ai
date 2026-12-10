import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../env/env_state.dart';
import '../../github/github_state.dart';
import '../../ops/ops_state.dart';

/// Target id for the on-device checkout.
const workspaceTarget = 'workspace';

String serverTarget(String serverId) => 'server:$serverId';

/// Horizontal "where" strip: each server, plus this phone's checkout.
class EnvPicker extends ConsumerWidget {
  const EnvPicker({super.key, required this.value, required this.onChanged});

  final String? value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final ws = ref.watch(workspaceProvider);
    final local = ref.watch(localWorkspaceProvider);
    final items = <(String, String, String, Tone?)>[
      for (final s in servers) (serverTarget(s.id), s.name, s.host, null),
      if (ws != null)
        (
          workspaceTarget,
          ws.ref.name,
          switch (local.phase) {
            WorkspacePhase.ready => 'on this phone · ${ws.branch}',
            WorkspacePhase.checkingOut => 'checking out…',
            WorkspacePhase.unavailable => 'needs the app',
            _ => 'tap to check out',
          },
          local.phase == WorkspacePhase.ready ? Tone.success : Tone.neutral,
        ),
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      height: 52,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(width: Space.sm),
        itemBuilder: (context, i) {
          final (id, title, sub, tone) = items[i];
          final selected = id == value;
          return Material(
            color: selected ? p.raised : p.surface,
            shape: RoundedRectangleBorder(
              borderRadius: const BorderRadius.all(Radii.md),
              side: BorderSide(color: selected ? p.accent : p.border),
            ),
            child: InkWell(
              borderRadius: const BorderRadius.all(Radii.md),
              onTap: () {
                if (id == workspaceTarget && local.phase == WorkspacePhase.none) {
                  ref.read(localWorkspaceProvider.notifier).checkout();
                }
                onChanged(id);
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (id == workspaceTarget)
                      Icon(Icons.phone_iphone_rounded, size: 16, color: selected ? p.accent : p.textMuted)
                    else
                      _ServerDot(serverId: id.substring(7)),
                    const SizedBox(width: 8),
                    Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5)),
                        Text(sub, style: SlashTheme.mono(size: 10.5, color: tone?.color(p) ?? p.textFaint, height: 1.3)),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ServerDot extends ConsumerWidget {
  const _ServerDot({required this.serverId});

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(telemetryProvider(serverId));
    final tone = t.error != null
        ? Tone.danger
        : t.snapshot == null
        ? Tone.neutral
        : t.snapshot!.healthy
        ? Tone.success
        : Tone.warning;
    return StatusDot(tone: tone, pulse: t.snapshot == null && t.error == null);
  }
}
