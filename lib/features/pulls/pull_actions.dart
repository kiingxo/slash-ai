import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../github/github_client.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import 'pulls_state.dart';

String reviewEventLabel(ReviewEvent e) => switch (e) {
  ReviewEvent.comment => 'Comment',
  ReviewEvent.approve => 'Approve',
  ReviewEvent.requestChanges => 'Request changes',
};

IconData reviewEventIcon(ReviewEvent e) => switch (e) {
  ReviewEvent.comment => Icons.chat_bubble_outline_rounded,
  ReviewEvent.approve => Icons.check_circle_outline_rounded,
  ReviewEvent.requestChanges => Icons.block_rounded,
};

/// Segmented picker for a review verdict.
class ReviewEventPicker extends StatelessWidget {
  const ReviewEventPicker({super.key, required this.value, required this.onChanged});

  final ReviewEvent value;
  final ValueChanged<ReviewEvent> onChanged;

  @override
  Widget build(BuildContext context) {
    final compact = context.isCompact;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SegmentedButton<ReviewEvent>(
        showSelectedIcon: false,
        segments: [
          for (final e in ReviewEvent.values)
            ButtonSegment(
              value: e,
              icon: Icon(reviewEventIcon(e), size: 16),
              label: Text(compact && e == ReviewEvent.requestChanges ? 'Changes' : reviewEventLabel(e)),
            ),
        ],
        selected: {value},
        onSelectionChanged: (s) => onChanged(s.first),
      ),
    );
  }
}

/// Opens the manual review composer.
Future<void> showReviewSheet(BuildContext context, PullKey key, {ReviewEvent initial = ReviewEvent.comment}) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (_) => _ReviewSheet(pullKey: key, initial: initial),
  );
}

class _ReviewSheet extends ConsumerStatefulWidget {
  const _ReviewSheet({required this.pullKey, required this.initial});

  final PullKey pullKey;
  final ReviewEvent initial;

  @override
  ConsumerState<_ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends ConsumerState<_ReviewSheet> {
  final _body = TextEditingController();
  late ReviewEvent _event = widget.initial;
  bool _sending = false;

  @override
  void dispose() {
    _body.dispose();
    super.dispose();
  }

  bool get _needsBody => _event != ReviewEvent.approve;

  Future<void> _submit() async {
    final gh = ref.read(githubProvider);
    if (gh == null) return;
    final text = _body.text.trim();
    if (_needsBody && text.isEmpty) {
      showToast(context, 'Add a comment for this review.', tone: Tone.warning);
      return;
    }
    setState(() => _sending = true);
    try {
      await gh.review(widget.pullKey.repo, widget.pullKey.number, event: _event, body: text);
      if (!mounted) return;
      refreshPull(ref, widget.pullKey);
      Navigator.pop(context);
      showToast(context, switch (_event) {
        ReviewEvent.approve => 'Approved',
        ReviewEvent.requestChanges => 'Changes requested',
        ReviewEvent.comment => 'Review comment posted',
      }, tone: Tone.success);
    } catch (e) {
      if (mounted) showToast(context, 'Review failed: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Review #${widget.pullKey.number}', style: context.text.titleMedium),
            const SizedBox(height: 2),
            Text(widget.pullKey.repo.fullName, style: TextStyle(color: p.textMuted, fontSize: 12.5)),
            const SizedBox(height: Space.lg),
            ReviewEventPicker(value: _event, onChanged: (e) => setState(() => _event = e)),
            const SizedBox(height: Space.md),
            TextField(
              controller: _body,
              autofocus: true,
              minLines: 4,
              maxLines: 10,
              decoration: InputDecoration(
                hintText: _needsBody ? 'Leave a comment (Markdown supported)' : 'Optional comment',
              ),
            ),
            const SizedBox(height: Space.lg),
            FilledButton.icon(
              onPressed: _sending ? null : _submit,
              style: _event == ReviewEvent.requestChanges
                  ? FilledButton.styleFrom(backgroundColor: p.danger)
                  : _event == ReviewEvent.approve
                  ? FilledButton.styleFrom(backgroundColor: p.success, foregroundColor: Colors.black)
                  : null,
              icon: _sending
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(reviewEventIcon(_event), size: 18),
              label: Text('Submit · ${reviewEventLabel(_event)}'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Lets the user pick a merge method, confirms, then merges.
Future<void> mergePull(BuildContext context, WidgetRef ref, PullRequest pr) async {
  final method = await showModalBottomSheet<MergeMethod>(
    context: context,
    useRootNavigator: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (context) => _MergeSheet(pr: pr),
  );
  if (method == null || !context.mounted) return;
  final label = _mergeLabel(method);
  final ok = await confirm(
    context,
    title: '$label #${pr.number}?',
    message: 'This merges ${pr.headRef} into ${pr.baseRef} on ${pr.repo.fullName}. It can\'t be undone from Slash.',
    confirmLabel: label,
  );
  if (!ok || !context.mounted) return;
  final gh = ref.read(githubProvider);
  if (gh == null) return;
  try {
    await gh.merge(pr.repo, pr.number, method: method);
    if (!context.mounted) return;
    refreshPull(ref, (repo: pr.repo, number: pr.number));
    showToast(context, 'Merged #${pr.number}', tone: Tone.success);
  } catch (e) {
    if (context.mounted) showToast(context, 'Merge failed: $e', tone: Tone.danger);
  }
}

String _mergeLabel(MergeMethod m) => switch (m) {
  MergeMethod.squash => 'Squash and merge',
  MergeMethod.merge => 'Create merge commit',
  MergeMethod.rebase => 'Rebase and merge',
};

class _MergeSheet extends StatelessWidget {
  const _MergeSheet({required this.pr});

  final PullRequest pr;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget option(MergeMethod m, IconData icon, String detail) => Padding(
      padding: const EdgeInsets.only(bottom: Space.sm),
      child: Panel(
        radius: Radii.md,
        padding: const EdgeInsets.all(Space.md),
        onTap: () => Navigator.pop(context, m),
        child: Row(
          children: [
            Icon(icon, color: p.accent, size: 20),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_mergeLabel(m), style: const TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(detail, style: TextStyle(fontSize: 12.5, color: p.textMuted)),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, color: p.textFaint),
          ],
        ),
      ),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.all(Space.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Merge #${pr.number}', style: context.text.titleMedium),
          const SizedBox(height: 2),
          Text('${pr.headRef} → ${pr.baseRef}', style: SlashTheme.mono(size: 12, color: p.textMuted)),
          if (pr.mergeable == false) ...[
            const SizedBox(height: Space.md),
            Panel(
              radius: Radii.md,
              padding: const EdgeInsets.all(Space.md),
              color: p.warning.withValues(alpha: 0.08),
              borderColor: p.warning.withValues(alpha: 0.35),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, color: p.warning, size: 18),
                  const SizedBox(width: Space.sm),
                  const Expanded(child: Text('GitHub reports conflicts with the base branch. The merge will likely fail.')),
                ],
              ),
            ),
          ],
          const SizedBox(height: Space.lg),
          option(MergeMethod.squash, Icons.compress_rounded, 'Combine all commits into one on ${pr.baseRef}.'),
          option(MergeMethod.merge, Icons.merge_rounded, 'Keep every commit and add a merge commit.'),
          option(MergeMethod.rebase, Icons.linear_scale_rounded, 'Replay commits onto ${pr.baseRef} without a merge commit.'),
        ],
      ),
    );
  }
}
