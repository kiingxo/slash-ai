import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import 'pulse.dart';

/// Responsive grid of equally sized tiles: 2 columns on phones, up to 5 wide.
class TileGrid extends StatelessWidget {
  const TileGrid({super.key, required this.children, this.minTileWidth = 170});

  final List<Widget> children;
  final double minTileWidth;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        const gap = Space.sm;
        final cols = ((box.maxWidth + gap) / (minTileWidth + gap)).floor().clamp(2, 5);
        final w = (box.maxWidth - gap * (cols - 1)) / cols;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [for (final c in children) SizedBox(width: w, child: c)],
        );
      },
    );
  }
}

class KpiTile extends StatelessWidget {
  const KpiTile({super.key, required this.label, required this.value, required this.icon, this.detail, this.tone = Tone.accent, this.unavailable = false});

  final String label;
  final String value;
  final IconData icon;
  final String? detail;
  final Tone tone;
  final bool unavailable;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final c = tone.color(p);
    return Panel(
      padding: const EdgeInsets.all(Space.md),
      radius: Radii.md,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: c),
              const SizedBox(width: 6),
              Expanded(
                child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: p.textMuted)),
              ),
            ],
          ),
          const SizedBox(height: Space.sm),
          Text(
            unavailable ? '—' : value,
            style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700, color: p.text, height: 1.1, letterSpacing: -0.5),
          ),
          const SizedBox(height: 2),
          Text(
            unavailable ? 'unavailable' : detail ?? '',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: unavailable ? p.warning : p.textFaint),
          ),
        ],
      ),
    );
  }
}

/// Bar chart of commits per bucket, drawn with plain containers.
class CommitsChart extends StatelessWidget {
  const CommitsChart({super.key, required this.buckets, required this.starts, required this.hourly});

  final List<int> buckets;
  final List<DateTime> starts;
  final bool hourly;

  String _label(DateTime t) {
    if (hourly) return '${t.hour.toString().padLeft(2, '0')}h';
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return buckets.length <= 7 ? days[t.weekday - 1] : '${t.month}/${t.day}';
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final max = buckets.fold<int>(0, (m, v) => v > m ? v : m);
    final total = buckets.fold<int>(0, (a, b) => a + b);
    final labelEvery = buckets.length <= 7 ? 1 : buckets.length <= 24 ? 4 : 5;
    const chartHeight = 120.0;
    return Panel(
      padding: const EdgeInsets.fromLTRB(Space.md, Space.md, Space.md, Space.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Commits per ${hourly ? 'hour' : 'day'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
                ),
              ),
              Text('peak $max · total $total', style: TextStyle(fontSize: 12, color: p.textFaint)),
            ],
          ),
          const SizedBox(height: Space.md),
          SizedBox(
            height: chartHeight,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (var i = 0; i < buckets.length; i++)
                  Expanded(
                    child: Tooltip(
                      message: '${buckets[i]} commit${buckets[i] == 1 ? '' : 's'} · ${hourly ? '${starts[i].hour}:00' : '${starts[i].month}/${starts[i].day}'}',
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: buckets.length > 14 ? 1 : 3),
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(end: max == 0 ? 0 : buckets[i] / max),
                          duration: Motion.medium,
                          curve: Motion.curve,
                          builder: (context, f, _) => Container(
                            height: 3 + (chartHeight - 3) * f,
                            decoration: BoxDecoration(
                              color: buckets[i] == 0 ? p.raised : Color.lerp(p.accent.withValues(alpha: 0.55), p.accent, f),
                              borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              for (var i = 0; i < buckets.length; i++)
                Expanded(
                  child: (buckets.length - 1 - i) % labelEvery == 0
                      ? Text(
                          _label(starts[i]),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.visible,
                          softWrap: false,
                          style: TextStyle(fontSize: 10, color: p.textFaint),
                        )
                      : const SizedBox.shrink(),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class ContributorsPanel extends StatelessWidget {
  const ContributorsPanel({super.key, required this.contributors});

  final List<Contributor> contributors;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final top = contributors.take(8).toList();
    final max = top.isEmpty ? 1 : top.first.commits;
    return Panel(
      padding: const EdgeInsets.all(Space.md),
      child: top.isEmpty
          ? Padding(
              padding: const EdgeInsets.all(Space.lg),
              child: Text('No commits in this window.', textAlign: TextAlign.center, style: TextStyle(color: p.textMuted)),
            )
          : Column(
              children: [
                for (final c in top)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Row(
                      children: [
                        Avatar(url: c.avatarUrl, name: c.name, size: 24),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          flex: 3,
                          child: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                        ),
                        Expanded(
                          flex: 2,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: LinearProgressIndicator(
                              value: c.commits / max,
                              minHeight: 5,
                              color: p.accent,
                              backgroundColor: p.raised,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 36,
                          child: Text('${c.commits}', textAlign: TextAlign.right, style: TextStyle(fontSize: 12.5, color: p.textMuted)),
                        ),
                      ],
                    ),
                  ),
                if (contributors.length > top.length)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text('+${contributors.length - top.length} more', style: TextStyle(fontSize: 12, color: p.textFaint)),
                  ),
              ],
            ),
    );
  }
}

class TimelinePanel extends StatelessWidget {
  const TimelinePanel({super.key, required this.events});

  final List<PulseEvent> events;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    if (events.isEmpty) {
      return Panel(
        child: Text('Quiet window — no releases, merges, new issues or CI failures.', textAlign: TextAlign.center, style: TextStyle(color: p.textMuted)),
      );
    }
    return Panel(
      padding: const EdgeInsets.symmetric(vertical: Space.xs),
      child: Column(
        children: [
          for (var i = 0; i < events.length; i++) _EventRow(event: events[i], last: i == events.length - 1),
        ],
      ),
    );
  }
}

class _EventRow extends StatelessWidget {
  const _EventRow({required this.event, required this.last});

  final PulseEvent event;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final (icon, tone) = switch (event.kind) {
      PulseEventKind.release => (Icons.sell_rounded, Tone.accent),
      PulseEventKind.merged => (Icons.merge_rounded, Tone.success),
      PulseEventKind.ciFailure => (Icons.cancel_rounded, Tone.danger),
      PulseEventKind.issueOpened => (Icons.adjust_rounded, Tone.info),
      PulseEventKind.prOpened => (Icons.call_split_rounded, Tone.neutral),
    };
    final c = tone.color(p);
    final url = event.url;
    return InkWell(
      onTap: url == null ? null : () => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(width: Space.md),
            SizedBox(
              width: 24,
              child: Column(
                children: [
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(color: c.withValues(alpha: 0.14), shape: BoxShape.circle),
                    child: Icon(icon, size: 13, color: c),
                  ),
                  if (!last) Expanded(child: Container(width: 1, color: p.border)),
                ],
              ),
            ),
            const SizedBox(width: Space.sm),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(event.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500)),
                    const SizedBox(height: 2),
                    Text(event.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: p.textMuted)),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.sm, Space.sm, Space.md, 0),
              child: Text(timeAgo(event.time), style: TextStyle(fontSize: 12, color: p.textFaint)),
            ),
          ],
        ),
      ),
    );
  }
}
