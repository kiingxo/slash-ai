import 'package:flutter/material.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/models.dart';
import '../pulls/pull_widgets.dart';

/// Open/closed state icon in GitHub's colours.
class IssueStateIcon extends StatelessWidget {
  const IssueStateIcon({super.key, required this.open, this.size = 18});

  final bool open;
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Icon(
      open ? Icons.radio_button_checked_rounded : Icons.check_circle_rounded,
      size: size,
      color: open ? p.success : p.accent,
    );
  }
}

class IssueRow extends StatelessWidget {
  const IssueRow({super.key, required this.issue, required this.onTap, this.onLabel});

  final Issue issue;
  final VoidCallback onTap;
  final ValueChanged<String>? onLabel;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final meta = TextStyle(fontSize: 12, color: p.textMuted);
    return Panel(
      onTap: onTap,
      radius: Radii.md,
      padding: const EdgeInsets.all(Space.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 1), child: IssueStateIcon(open: issue.open)),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  issue.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, height: 1.3),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Text('#${issue.number}', style: SlashTheme.mono(size: 11.5, color: p.textMuted)),
                    Flexible(
                      child: Text(
                        '  ·  ${issue.author.login}${issue.updatedAt == null ? '' : '  ·  ${timeAgo(issue.updatedAt)}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: meta,
                      ),
                    ),
                  ],
                ),
                if (issue.labels.isNotEmpty) ...[
                  const SizedBox(height: Space.sm),
                  LabelPills(issue.labels, max: 4, onTap: onLabel),
                ],
              ],
            ),
          ),
          if (issue.comments > 0) ...[
            const SizedBox(width: Space.sm),
            Icon(Icons.chat_bubble_outline_rounded, size: 14, color: p.textFaint),
            const SizedBox(width: 3),
            Text('${issue.comments}', style: TextStyle(fontSize: 12, color: p.textFaint)),
          ],
        ],
      ),
    );
  }
}
