import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../shell/page_scaffold.dart';
import '../shell/workspace_picker.dart';
import 'pull_widgets.dart';
import 'pulls_state.dart';

export 'pull_detail_page.dart' show PullDetailPage;

/// Pull request inbox: review requests, your PRs and the workspace repo.
class PullsPage extends ConsumerStatefulWidget {
  const PullsPage({super.key});

  @override
  ConsumerState<PullsPage> createState() => _PullsPageState();
}

class _PullsPageState extends ConsumerState<PullsPage> {
  final _search = TextEditingController();
  PullInbox _box = PullInbox.review;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  PullInboxKey _key(PullInbox box, RepoRef? repo) => (box: box, repo: box == PullInbox.repo ? repo : null);

  bool _matches(PullRequest pr, String q) {
    if (q.isEmpty) return true;
    final hay = [
      pr.title,
      pr.repo.fullName,
      '#${pr.number}',
      pr.author.login,
      ...pr.labels,
    ].join(' ').toLowerCase();
    return q.toLowerCase().split(RegExp(r'\s+')).every(hay.contains);
  }

  @override
  Widget build(BuildContext context) {
    final gh = ref.watch(githubProvider);
    final ws = ref.watch(workspaceProvider);
    if (gh == null) {
      return const PageScaffold(title: 'Pull requests', body: GitHubSignedOut(what: 'your pull requests'));
    }
    final repo = ws?.ref;
    final key = _key(_box, repo);
    final value = ref.watch(pullInboxProvider(key));

    int? count(PullInbox box) {
      if (box == PullInbox.repo && repo == null) return null;
      return ref.watch(pullInboxProvider(_key(box, repo))).value?.length;
    }

    return PageScaffold(
      title: 'Pull requests',
      subtitle: ws?.ref.fullName,
      actions: [
        IconButton(
          tooltip: 'Refresh',
          onPressed: () => ref.invalidate(pullInboxProvider(key)),
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      body: Column(
        children: [
          ContentWidth(
            child: Padding(
              padding: pagePadding(context).copyWith(top: Space.sm, bottom: Space.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SegmentedButton<PullInbox>(
                      showSelectedIcon: false,
                      segments: [
                        for (final b in PullInbox.values)
                          ButtonSegment(
                            value: b,
                            icon: Icon(switch (b) {
                              PullInbox.review => Icons.rate_review_outlined,
                              PullInbox.mine => Icons.person_outline_rounded,
                              PullInbox.repo => Icons.folder_outlined,
                            }, size: 16),
                            label: Text(count(b) == null ? b.label : '${b.label}  ${count(b)}'),
                          ),
                      ],
                      selected: {_box},
                      onSelectionChanged: (s) => setState(() => _box = s.first),
                    ),
                  ),
                  const SizedBox(height: Space.sm),
                  FilterField(controller: _search, hint: 'Filter by title, repo, author, label…'),
                ],
              ),
            ),
          ),
          Expanded(
            child: _box == PullInbox.repo && repo == null
                ? EmptyState(
                    icon: Icons.folder_open_rounded,
                    title: 'No repository selected',
                    message: 'Pick a workspace repository to see its open pull requests.',
                    action: FilledButton.icon(
                      onPressed: () => showWorkspacePicker(context),
                      icon: const Icon(Icons.folder_rounded, size: 18),
                      label: const Text('Choose repository'),
                    ),
                  )
                : AsyncView(
                    value: value,
                    onRetry: () => ref.invalidate(pullInboxProvider(key)),
                    loading: ContentWidth(
                      child: Padding(
                        padding: pagePadding(context).copyWith(top: Space.sm),
                        child: const SkeletonList(height: 84),
                      ),
                    ),
                    data: (pulls) {
                      final q = _search.text.trim();
                      final shown = pulls.where((p) => _matches(p, q)).toList();
                      return RefreshIndicator(
                        onRefresh: () => ref.refresh(pullInboxProvider(key).future),
                        child: shown.isEmpty
                            ? ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                children: [_empty(q.isNotEmpty)],
                              )
                            : ListView.separated(
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding: pagePadding(context).copyWith(top: Space.xs, bottom: Space.xxl),
                                itemCount: shown.length,
                                separatorBuilder: (_, _) => const SizedBox(height: Space.sm),
                                itemBuilder: (context, i) => ContentWidth(
                                  child: PullRow(
                                    pr: shown[i],
                                    showRepo: _box != PullInbox.repo,
                                    onTap: () => context.go(Routes.pull(shown[i].repo, shown[i].number)),
                                  ),
                                ),
                              ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _empty(bool filtered) {
    if (filtered) {
      return const EmptyState(
        icon: Icons.search_off_rounded,
        title: 'No matches',
        message: 'No pull requests match your filter.',
      );
    }
    return switch (_box) {
      PullInbox.review => const EmptyState(
        icon: Icons.done_all_rounded,
        title: 'Inbox zero',
        message: 'Nobody is waiting on your review right now.',
      ),
      PullInbox.mine => const EmptyState(
        icon: Icons.call_split_rounded,
        title: 'No open pull requests',
        message: 'Pull requests you open on GitHub show up here.',
      ),
      PullInbox.repo => const EmptyState(
        icon: Icons.call_split_rounded,
        title: 'No open pull requests',
        message: 'This repository has no open pull requests.',
      ),
    };
  }
}
