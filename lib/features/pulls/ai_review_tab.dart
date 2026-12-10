import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../github/github_client.dart';
import 'ai_review.dart';
import 'pull_actions.dart';
import 'pull_widgets.dart';
import 'pulls_state.dart';

/// Starts an AI review, or points to Settings when no model is configured.
Future<void> startAiReview(BuildContext context, WidgetRef ref, PullKey key) async {
  if (ref.read(llmProvider) == null) {
    showToast(
      context,
      'Add an AI provider in Settings to use AI review.',
      tone: Tone.warning,
      actionLabel: 'Settings',
      onAction: () => context.push(Routes.settings),
    );
    return;
  }
  await ref.read(aiReviewProvider(key).notifier).run();
}

class AiReviewTab extends ConsumerStatefulWidget {
  const AiReviewTab({super.key, required this.pullKey});

  final PullKey pullKey;

  @override
  ConsumerState<AiReviewTab> createState() => _AiReviewTabState();
}

class _AiReviewTabState extends ConsumerState<AiReviewTab> with AutomaticKeepAliveClientMixin {
  final _summary = TextEditingController();
  ReviewEvent _event = ReviewEvent.comment;
  AiReview? _seededFrom;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _summary.dispose();
    super.dispose();
  }

  Future<void> _post() async {
    final ctrl = ref.read(aiReviewProvider(widget.pullKey).notifier);
    try {
      await ctrl.post(_event);
      if (!mounted) return;
      refreshPull(ref, widget.pullKey);
      showToast(context, 'Review posted to GitHub', tone: Tone.success);
    } catch (e) {
      if (mounted) showToast(context, 'Couldn\'t post review: $e', tone: Tone.danger);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final state = ref.watch(aiReviewProvider(widget.pullKey));
    final review = state.review;
    if (review != null && !identical(review, _seededFrom)) {
      _seededFrom = review;
      _summary.text = state.summary;
    }
    final body = switch (state.status) {
      AiReviewStatus.idle => _Intro(onStart: () => startAiReview(context, ref, widget.pullKey)),
      AiReviewStatus.running => _Running(prompt: state.prompt),
      AiReviewStatus.failed => ErrorState(
        error: state.error ?? 'Unknown error',
        onRetry: () => startAiReview(context, ref, widget.pullKey),
      ),
      _ => _results(state, review!),
    };
    return AnimatedSwitcher(duration: Motion.medium, child: KeyedSubtree(key: ValueKey(state.status == AiReviewStatus.posting ? AiReviewStatus.ready : state.status), child: body));
  }

  Widget _results(AiReviewState state, AiReview review) {
    final p = context.palette;
    final ctrl = ref.read(aiReviewProvider(widget.pullKey).notifier);
    final posted = state.status == AiReviewStatus.posted;
    final posting = state.status == AiReviewStatus.posting;
    final count = state.selected.length;
    final prompt = state.prompt;
    return ListView(
      padding: pagePadding(context).copyWith(top: Space.md, bottom: Space.xxl),
      children: [
        ContentWidth(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (prompt != null && prompt.isPartial) ...[
                _Notice(
                  icon: Icons.content_cut_rounded,
                  tone: Tone.warning,
                  text: 'This PR is large, so the model saw a shortened diff '
                      '(${prompt.includedFiles} file${prompt.includedFiles == 1 ? '' : 's'} reviewed'
                      '${prompt.truncatedFiles.isEmpty ? '' : ', ${prompt.truncatedFiles.length} cut short'}'
                      '${prompt.omittedFiles.isEmpty ? '' : ', ${prompt.omittedFiles.length} skipped'}). '
                      'Give the rest a manual look.',
                ),
                const SizedBox(height: Space.md),
              ],
              if (posted) ...[
                const _Notice(icon: Icons.check_circle_rounded, tone: Tone.success, text: 'Posted to GitHub.'),
                const SizedBox(height: Space.md),
              ],
              Panel(
                borderColor: p.accent.withValues(alpha: 0.35),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.auto_awesome_rounded, size: 18, color: p.accent),
                        const SizedBox(width: Space.sm),
                        Text('AI summary', style: context.text.titleSmall),
                        const Spacer(),
                        Pill(
                          '${review.risk.name} risk',
                          tone: switch (review.risk) {
                            ReviewRisk.low => Tone.success,
                            ReviewRisk.medium => Tone.warning,
                            ReviewRisk.high => Tone.danger,
                          },
                          icon: Icons.shield_outlined,
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.md),
                    TextField(
                      controller: _summary,
                      enabled: !posted && !posting,
                      minLines: 3,
                      maxLines: 12,
                      onChanged: ctrl.editSummary,
                      decoration: const InputDecoration(hintText: 'Review summary'),
                    ),
                  ],
                ),
              ),
              SectionHeader(
                review.comments.isEmpty ? 'No line comments' : 'Line comments · ${review.comments.length}',
                trailing: review.comments.isEmpty || posted
                    ? null
                    : TextButton(
                        onPressed: () => ctrl.selectAll(count != review.comments.length),
                        child: Text(count == review.comments.length ? 'Select none' : 'Select all'),
                      ),
              ),
              if (review.comments.isEmpty)
                Panel(
                  child: Text(
                    'The model found nothing worth flagging line by line.',
                    style: TextStyle(color: p.textMuted),
                  ),
                ),
              for (var i = 0; i < review.comments.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: Space.sm),
                  child: _CommentCard(
                    comment: review.comments[i],
                    selected: state.selected.contains(i),
                    onToggle: posted || posting ? null : () => ctrl.toggle(i),
                  ),
                ),
              const SizedBox(height: Space.lg),
              if (!posted) ...[
                ReviewEventPicker(value: _event, onChanged: (e) => setState(() => _event = e)),
                const SizedBox(height: Space.md),
                FilledButton.icon(
                  onPressed: posting ? null : _post,
                  icon: posting
                      ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.send_rounded, size: 18),
                  label: Text(
                    '${reviewEventLabel(_event)} · ${count == 0 ? 'summary only' : '$count comment${count == 1 ? '' : 's'}'}',
                  ),
                ),
              ],
              const SizedBox(height: Space.sm),
              TextButton.icon(
                onPressed: posting ? null : () => startAiReview(context, ref, widget.pullKey),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Run again'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Intro extends StatelessWidget {
  const _Intro({required this.onStart});

  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) => EmptyState(
    icon: Icons.auto_awesome_rounded,
    title: 'AI review',
    message:
        'Get a summary, a risk level and line-by-line comments. Nothing is posted until you pick what to send.',
    action: FilledButton.icon(
      onPressed: onStart,
      icon: const Icon(Icons.auto_awesome_rounded, size: 18),
      label: const Text('Review this PR'),
    ),
  );
}

class _Running extends StatelessWidget {
  const _Running({this.prompt});

  final ReviewPrompt? prompt;

  @override
  Widget build(BuildContext context) {
    final p = prompt;
    return ListView(
      padding: pagePadding(context).copyWith(top: Space.lg),
      children: [
        ContentWidth(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LoadingState(
                label: p == null
                    ? 'Gathering the diff…'
                    : 'Reviewing ${p.includedFiles} file${p.includedFiles == 1 ? '' : 's'}…',
              ),
              if (p != null && p.isPartial) ...[
                const SizedBox(height: Space.lg),
                const _Notice(
                  icon: Icons.content_cut_rounded,
                  tone: Tone.warning,
                  text: 'Large PR — the diff was shortened to fit the model.',
                ),
              ],
              const SizedBox(height: Space.xl),
              const SkeletonList(count: 3, height: 72),
            ],
          ),
        ),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.tone, required this.text});

  final IconData icon;
  final Tone tone;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = tone.color(context.palette);
    return Panel(
      radius: Radii.md,
      padding: const EdgeInsets.all(Space.md),
      color: c.withValues(alpha: 0.08),
      borderColor: c.withValues(alpha: 0.3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: c),
          const SizedBox(width: Space.sm),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 13, height: 1.4))),
        ],
      ),
    );
  }
}

class _CommentCard extends StatelessWidget {
  const _CommentCard({required this.comment, required this.selected, this.onToggle});

  final AiReviewComment comment;
  final bool selected;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final where = comment.line > 0 ? '${comment.path}:${comment.line}' : comment.path;
    return Panel(
      onTap: onToggle,
      radius: Radii.md,
      padding: const EdgeInsets.fromLTRB(4, Space.sm, Space.md, Space.md),
      borderColor: selected ? p.accent.withValues(alpha: 0.45) : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(value: selected, onChanged: onToggle == null ? null : (_) => onToggle!()),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Pill(
                      comment.severity.name,
                      tone: switch (comment.severity) {
                        CommentSeverity.nit => Tone.neutral,
                        CommentSeverity.suggestion => Tone.info,
                        CommentSeverity.issue => Tone.danger,
                      },
                    ),
                    Text(where, style: SlashTheme.mono(size: 12, color: p.textMuted)),
                  ],
                ),
                if (!comment.isValid) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(Icons.info_outline_rounded, size: 14, color: p.warning),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '${comment.problem} — will be added to the summary instead of inline.',
                          style: TextStyle(fontSize: 12, color: p.warning),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: Space.sm),
                MarkdownView(comment.body, compact: true),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
