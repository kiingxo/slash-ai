import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/models.dart';

/// Centers content at a readable width on wide screens.
class ContentWidth extends StatelessWidget {
  const ContentWidth({super.key, required this.child, this.maxWidth = 900});

  final Widget child;
  final double maxWidth;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: child,
    ),
  );
}

/// Horizontal page padding that grows a little on wide screens.
EdgeInsets pagePadding(BuildContext context) => EdgeInsets.symmetric(
  horizontal: context.isCompact ? Space.md : Space.xl,
);

/// Shown when GitHub isn't connected.
class GitHubSignedOut extends StatelessWidget {
  const GitHubSignedOut({super.key, required this.what});

  final String what;

  @override
  Widget build(BuildContext context) => EmptyState(
    icon: Icons.link_off_rounded,
    title: 'Connect GitHub',
    message: 'Sign in with GitHub in Settings to see $what.',
    action: FilledButton.icon(
      onPressed: () => context.push(Routes.settings),
      icon: const Icon(Icons.settings_rounded, size: 18),
      label: const Text('Open Settings'),
    ),
  );
}

class PrStatePill extends StatelessWidget {
  const PrStatePill(this.state, {super.key});

  final PrState state;

  @override
  Widget build(BuildContext context) => switch (state) {
    PrState.open => const Pill('Open', tone: Tone.success, icon: Icons.call_split_rounded),
    PrState.draft => const Pill('Draft', icon: Icons.edit_note_rounded),
    PrState.merged => const Pill('Merged', tone: Tone.accent, icon: Icons.merge_rounded),
    PrState.closed => const Pill('Closed', tone: Tone.danger, icon: Icons.close_rounded),
  };
}

/// Label pills, capped at [max] with a "+n" overflow pill.
class LabelPills extends StatelessWidget {
  const LabelPills(this.labels, {super.key, this.max = 3, this.onTap});

  final List<String> labels;
  final int max;
  final ValueChanged<String>? onTap;

  @override
  Widget build(BuildContext context) {
    final shown = labels.take(max).toList();
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final l in shown)
          onTap == null
              ? Pill(l, tone: Tone.info)
              : InkWell(
                  borderRadius: const BorderRadius.all(Radii.sm),
                  onTap: () => onTap!(l),
                  child: Pill(l, tone: Tone.info),
                ),
        if (labels.length > max) Pill('+${labels.length - max}'),
      ],
    );
  }
}

/// One pull request in a list.
class PullRow extends StatelessWidget {
  const PullRow({super.key, required this.pr, required this.onTap, this.showRepo = true});

  final PullRequest pr;
  final VoidCallback onTap;
  final bool showRepo;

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
          Avatar(url: pr.author.avatarUrl, name: pr.author.login, size: 30),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  pr.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, height: 1.3),
                ),
                const SizedBox(height: 4),
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: showRepo ? '${pr.repo.fullName}#${pr.number}' : '#${pr.number}',
                        style: SlashTheme.mono(size: 11.5, color: p.textMuted),
                      ),
                      TextSpan(text: '  ·  ${pr.author.login}', style: meta),
                      if (pr.updatedAt != null) TextSpan(text: '  ·  ${timeAgo(pr.updatedAt)}', style: meta),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: Space.sm),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    PrStatePill(pr.state),
                    if (pr.additions + pr.deletions > 0)
                      DiffStat(additions: pr.additions, deletions: pr.deletions),
                    if (pr.labels.isNotEmpty) LabelPills(pr.labels),
                  ],
                ),
              ],
            ),
          ),
          if (pr.comments > 0) ...[
            const SizedBox(width: Space.sm),
            Icon(Icons.chat_bubble_outline_rounded, size: 14, color: p.textFaint),
            const SizedBox(width: 3),
            Text('${pr.comments}', style: TextStyle(fontSize: 12, color: p.textFaint)),
          ],
        ],
      ),
    );
  }
}

/// A comment or review in a conversation thread.
class ConversationTile extends StatelessWidget {
  const ConversationTile({super.key, required this.comment, this.highlight = false});

  final Comment comment;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      padding: EdgeInsets.zero,
      radius: Radii.md,
      borderColor: highlight ? p.accent.withValues(alpha: 0.4) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: p.raised,
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
            child: Row(
              children: [
                Avatar(url: comment.author.avatarUrl, name: comment.author.login, size: 22),
                const SizedBox(width: Space.sm),
                Flexible(
                  child: Text(
                    comment.author.login,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                  ),
                ),
                const Spacer(),
                Text(timeAgo(comment.createdAt), style: TextStyle(fontSize: 12, color: p.textFaint)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(Space.md),
            child: comment.body.trim().isEmpty
                ? Text('No content', style: TextStyle(color: p.textFaint, fontStyle: FontStyle.italic))
                : MarkdownView(comment.body, compact: true),
          ),
        ],
      ),
    );
  }
}

/// Search field used above lists.
class FilterField extends StatelessWidget {
  const FilterField({super.key, required this.controller, required this.hint});

  final TextEditingController controller;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: controller,
      builder: (context, value, _) => TextField(
        controller: controller,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          isDense: true,
          hintText: hint,
          prefixIcon: const Icon(Icons.search_rounded, size: 18),
          suffixIcon: value.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Clear',
                  icon: const Icon(Icons.close_rounded, size: 16),
                  onPressed: controller.clear,
                ),
        ),
      ),
    );
  }
}
