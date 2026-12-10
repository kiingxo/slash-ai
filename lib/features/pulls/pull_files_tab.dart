import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../github/models.dart';
import 'ai_review.dart';
import 'pull_widgets.dart';
import 'pulls_state.dart';

/// Changed files, each expandable to its diff.
class PullFilesTab extends ConsumerStatefulWidget {
  const PullFilesTab({super.key, required this.pullKey});

  final PullKey pullKey;

  @override
  ConsumerState<PullFilesTab> createState() => _PullFilesTabState();
}

class _PullFilesTabState extends ConsumerState<PullFilesTab> with AutomaticKeepAliveClientMixin {
  final _open = <String>{};
  bool _seeded = false;

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final value = ref.watch(pullFilesProvider(widget.pullKey));
    final review = ref.watch(aiReviewProvider(widget.pullKey)).review;
    final aiCounts = <String, int>{};
    for (final c in review?.comments ?? const <AiReviewComment>[]) {
      aiCounts[c.path] = (aiCounts[c.path] ?? 0) + 1;
    }
    return AsyncView(
      value: value,
      onRetry: () => ref.invalidate(pullFilesProvider(widget.pullKey)),
      loading: Padding(padding: pagePadding(context).copyWith(top: Space.lg), child: const SkeletonList(height: 44)),
      data: (files) {
        if (files.isEmpty) {
          return const EmptyState(icon: Icons.description_outlined, title: 'No file changes');
        }
        if (!_seeded) {
          _seeded = true;
          // Small PRs open fully; big ones stay collapsed.
          final lines = files.fold(0, (n, f) => n + f.additions + f.deletions);
          if (files.length <= 3 && lines <= 400) _open.addAll(files.map((f) => f.path));
        }
        final adds = files.fold(0, (n, f) => n + f.additions);
        final dels = files.fold(0, (n, f) => n + f.deletions);
        final allOpen = _open.length == files.length;
        return RefreshIndicator(
          onRefresh: () => ref.refresh(pullFilesProvider(widget.pullKey).future),
          child: ListView(
            padding: pagePadding(context).copyWith(top: Space.md, bottom: Space.xxl),
            children: [
              ContentWidth(
                child: Row(
                  children: [
                    Text(
                      '${files.length} file${files.length == 1 ? '' : 's'} changed',
                      style: TextStyle(color: context.palette.textMuted, fontSize: 13),
                    ),
                    const SizedBox(width: Space.sm),
                    DiffStat(additions: adds, deletions: dels),
                    const Spacer(),
                    TextButton(
                      onPressed: () => setState(() {
                        allOpen ? _open.clear() : _open.addAll(files.map((f) => f.path));
                      }),
                      child: Text(allOpen ? 'Collapse all' : 'Expand all'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Space.sm),
              for (final f in files)
                Padding(
                  padding: const EdgeInsets.only(bottom: Space.sm),
                  child: ContentWidth(
                    child: _FilePanel(
                      file: f,
                      open: _open.contains(f.path),
                      aiComments: aiCounts[f.path] ?? 0,
                      onToggle: () => setState(() {
                        if (!_open.remove(f.path)) _open.add(f.path);
                      }),
                    ),
                  ),
                ),
              if (files.length >= 100)
                ContentWidth(
                  child: Padding(
                    padding: const EdgeInsets.all(Space.md),
                    child: Text(
                      'Showing the first 100 files. Open the PR on GitHub to see the rest.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: context.palette.textFaint, fontSize: 12.5),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _FilePanel extends StatelessWidget {
  const _FilePanel({required this.file, required this.open, required this.onToggle, this.aiComments = 0});

  final PrFile file;
  final bool open;
  final VoidCallback onToggle;
  final int aiComments;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final (icon, tone) = switch (file.status) {
      'added' => (Icons.add_box_outlined, Tone.success),
      'removed' => (Icons.indeterminate_check_box_outlined, Tone.danger),
      'renamed' => (Icons.drive_file_rename_outline_rounded, Tone.info),
      _ => (Icons.edit_note_rounded, Tone.warning),
    };
    final slash = file.path.lastIndexOf('/');
    final dir = slash < 0 ? '' : file.path.substring(0, slash + 1);
    final name = file.path.substring(slash + 1);
    return Panel(
      padding: EdgeInsets.zero,
      radius: Radii.md,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
              child: Row(
                children: [
                  AnimatedRotation(
                    turns: open ? 0.25 : 0,
                    duration: Motion.fast,
                    child: Icon(Icons.chevron_right_rounded, size: 18, color: p.textFaint),
                  ),
                  const SizedBox(width: 4),
                  Tooltip(message: file.status, child: Icon(icon, size: 16, color: tone.color(p))),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: dir, style: TextStyle(color: p.textFaint)),
                          TextSpan(text: name, style: TextStyle(color: p.text, fontWeight: FontWeight.w600)),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SlashTheme.mono(size: 12.5),
                    ),
                  ),
                  if (aiComments > 0) ...[
                    const SizedBox(width: Space.sm),
                    Pill('$aiComments', tone: Tone.accent, icon: Icons.auto_awesome_rounded),
                  ],
                  const SizedBox(width: Space.sm),
                  DiffStat(additions: file.additions, deletions: file.deletions),
                ],
              ),
            ),
          ),
          if (open) ...[
            Divider(height: 1, color: p.border),
            if (file.patch == null)
              Padding(
                padding: const EdgeInsets.all(Space.lg),
                child: Row(
                  children: [
                    Icon(Icons.visibility_off_outlined, size: 16, color: p.textFaint),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Text(
                        'Diff not available — the file is binary or too large to display.',
                        style: TextStyle(color: p.textMuted, fontSize: 13),
                      ),
                    ),
                  ],
                ),
              )
            else
              DiffView.patch(file.patch!),
          ],
        ],
      ),
    );
  }
}
