import 'package:flutter/material.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/models.dart';
import 'ci_logic.dart';

Tone runTone(RunStatus s) => switch (s) {
  RunStatus.success => Tone.success,
  RunStatus.failure => Tone.danger,
  RunStatus.running => Tone.warning,
  RunStatus.queued => Tone.info,
  RunStatus.cancelled || RunStatus.skipped || RunStatus.other => Tone.neutral,
};

String runLabel(RunStatus s) => switch (s) {
  RunStatus.success => 'Success',
  RunStatus.failure => 'Failed',
  RunStatus.running => 'Running',
  RunStatus.queued => 'Queued',
  RunStatus.cancelled => 'Cancelled',
  RunStatus.skipped => 'Skipped',
  RunStatus.other => 'Completed',
};

/// Status glyph; running states pulse.
class RunStatusIcon extends StatelessWidget {
  const RunStatusIcon(this.status, {super.key, this.size = 18});

  final RunStatus status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = runTone(status).color(context.palette);
    if (isActive(status)) {
      return SizedBox.square(
        dimension: size,
        child: Center(
          child: Transform.scale(
            scale: size / 14,
            child: StatusDot(tone: runTone(status), pulse: status == RunStatus.running),
          ),
        ),
      );
    }
    return Icon(
      switch (status) {
        RunStatus.success => Icons.check_circle_rounded,
        RunStatus.failure => Icons.cancel_rounded,
        RunStatus.cancelled => Icons.do_not_disturb_on_rounded,
        RunStatus.skipped => Icons.remove_circle_outline_rounded,
        _ => Icons.circle_outlined,
      },
      size: size,
      color: c,
    );
  }
}

/// One row in the runs list.
class RunTile extends StatelessWidget {
  const RunTile({super.key, required this.run, required this.onTap});

  final WorkflowRun run;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final dur = run.duration;
    final meta = TextStyle(fontSize: 12, color: p.textMuted);
    return Panel(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
      radius: Radii.md,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 2), child: RunStatusIcon(run.status)),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  run.title.isEmpty ? run.name : run.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                ),
                const SizedBox(height: 3),
                Text(
                  '${run.name} · #${run.runNumber} · ${run.event.replaceAll('_', ' ')}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: meta,
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Flexible(child: _BranchPill(run.branch)),
                    const SizedBox(width: Space.sm),
                    if (run.actor != null) ...[
                      Avatar(url: run.actor!.avatarUrl, name: run.actor!.login, size: 16),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(run.actor!.login, maxLines: 1, overflow: TextOverflow.ellipsis, style: meta),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: Space.sm),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(timeAgo(run.createdAt), style: meta),
              const SizedBox(height: 3),
              if (dur != null && !isActive(run.status))
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.timer_outlined, size: 12, color: p.textFaint),
                    const SizedBox(width: 3),
                    Text(formatDuration(dur), style: TextStyle(fontSize: 12, color: p.textFaint)),
                  ],
                )
              else if (isActive(run.status))
                Text(runLabel(run.status), style: TextStyle(fontSize: 12, color: runTone(run.status).color(p))),
            ],
          ),
        ],
      ),
    );
  }
}

class _BranchPill extends StatelessWidget {
  const _BranchPill(this.branch);

  final String branch;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: p.raised,
        borderRadius: const BorderRadius.all(Radii.sm),
        border: Border.all(color: p.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.call_split_rounded, size: 11, color: p.textMuted),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              branch,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SlashTheme.mono(size: 11, color: p.textMuted).copyWith(height: 1.2),
            ),
          ),
        ],
      ),
    );
  }
}

/// Success rate as a strip of coloured ticks + the latest run per workflow.
class HealthStrip extends StatelessWidget {
  const HealthStrip({super.key, required this.health, required this.onOpen});

  final RunHealth health;
  final ValueChanged<WorkflowRun> onOpen;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final rate = health.successRate;
    final rateColor = rate == null
        ? p.textMuted
        : rate >= 0.9
        ? p.success
        : rate >= 0.7
        ? p.warning
        : p.danger;
    // Oldest on the left so the strip reads like a timeline.
    final ticks = health.recent.reversed.toList();
    return Panel(
      padding: const EdgeInsets.all(Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                rate == null ? '—' : '${(rate * 100).round()}%',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: rateColor, height: 1),
              ),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Text(
                  'success · last ${health.recent.length} runs',
                  style: TextStyle(fontSize: 12, color: p.textMuted),
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          SizedBox(
            height: 22,
            child: Row(
              children: [
                for (final r in ticks)
                  Expanded(
                    child: Tooltip(
                      message: '${r.name} #${r.runNumber} · ${runLabel(r.status)}',
                      child: GestureDetector(
                        onTap: () => onOpen(r),
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 1.5),
                          decoration: BoxDecoration(
                            color: runTone(r.status).color(p).withValues(alpha: isActive(r.status) ? 0.5 : 0.85),
                            borderRadius: const BorderRadius.all(Radius.circular(3)),
                          ),
                        ),
                      ),
                    ),
                  ),
                for (var i = ticks.length; i < 20; i++)
                  Expanded(
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: 1.5),
                      decoration: BoxDecoration(
                        color: p.raised,
                        borderRadius: const BorderRadius.all(Radius.circular(3)),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (health.latestByWorkflow.isNotEmpty) ...[
            const SizedBox(height: Space.md),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final r in health.latestByWorkflow)
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    avatar: RunStatusIcon(r.status, size: 14),
                    label: Text(r.name, style: const TextStyle(fontSize: 12)),
                    side: BorderSide(color: p.border),
                    backgroundColor: p.raised,
                    onPressed: () => onOpen(r),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
