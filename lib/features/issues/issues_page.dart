import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../pulls/pull_widgets.dart';
import '../shell/page_scaffold.dart';
import '../shell/workspace_picker.dart';
import 'issue_widgets.dart';
import 'issues_state.dart';
import 'new_issue_sheet.dart';

export 'issue_detail_page.dart' show IssueDetailPage;

/// Issues for the workspace repository.
class IssuesPage extends ConsumerStatefulWidget {
  const IssuesPage({super.key});

  @override
  ConsumerState<IssuesPage> createState() => _IssuesPageState();
}

class _IssuesPageState extends ConsumerState<IssuesPage> {
  final _search = TextEditingController();
  bool _open = true;
  String? _label;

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

  Future<void> _newIssue(RepoRef repo) async {
    final issue = await showNewIssueSheet(context, repo);
    if (issue == null || !mounted) return;
    ref.invalidate(issueListProvider((repo: repo, open: true)));
    showToast(context, 'Created #${issue.number}', tone: Tone.success);
    context.go(Routes.issue(repo, issue.number));
  }

  @override
  Widget build(BuildContext context) {
    final gh = ref.watch(githubProvider);
    final ws = ref.watch(workspaceProvider);
    if (gh == null) {
      return const PageScaffold(title: 'Issues', body: GitHubSignedOut(what: 'issues'));
    }
    if (ws == null) {
      return PageScaffold(
        title: 'Issues',
        body: EmptyState(
          icon: Icons.folder_open_rounded,
          title: 'Pick a repository',
          message: 'Issues follow your workspace. Choose a repository to see and file issues.',
          action: FilledButton.icon(
            onPressed: () => showWorkspacePicker(context),
            icon: const Icon(Icons.folder_rounded, size: 18),
            label: const Text('Choose repository'),
          ),
        ),
      );
    }
    final repo = ws.ref;
    final key = (repo: repo, open: _open);
    final value = ref.watch(issueListProvider(key));

    return PageScaffold(
      title: 'Issues',
      subtitle: repo.fullName,
      actions: [
        IconButton(
          tooltip: 'Switch repository',
          onPressed: () => showWorkspacePicker(context),
          icon: const Icon(Icons.swap_horiz_rounded),
        ),
        IconButton(
          tooltip: 'Refresh',
          onPressed: () => ref.invalidate(issueListProvider(key)),
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _newIssue(repo),
        icon: const Icon(Icons.add_rounded),
        label: const Text('New issue'),
      ),
      body: Column(
        children: [
          ContentWidth(
            child: Padding(
              padding: pagePadding(context).copyWith(top: Space.sm, bottom: Space.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      SegmentedButton<bool>(
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(value: true, icon: Icon(Icons.radio_button_checked_rounded, size: 16), label: Text('Open')),
                          ButtonSegment(value: false, icon: Icon(Icons.check_circle_outline_rounded, size: 16), label: Text('Closed')),
                        ],
                        selected: {_open},
                        onSelectionChanged: (s) => setState(() => _open = s.first),
                      ),
                      if (!context.isCompact) ...[
                        const SizedBox(width: Space.md),
                        Expanded(child: FilterField(controller: _search, hint: 'Filter issues…')),
                      ],
                    ],
                  ),
                  if (context.isCompact) ...[
                    const SizedBox(height: Space.sm),
                    FilterField(controller: _search, hint: 'Filter issues…'),
                  ],
                  if (_label != null) ...[
                    const SizedBox(height: Space.sm),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: InputChip(
                        avatar: const Icon(Icons.label_outline_rounded, size: 16),
                        label: Text(_label!),
                        onDeleted: () => setState(() => _label = null),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Expanded(
            child: AsyncView(
              value: value,
              onRetry: () => ref.invalidate(issueListProvider(key)),
              loading: ContentWidth(
                child: Padding(
                  padding: pagePadding(context).copyWith(top: Space.sm),
                  child: const SkeletonList(height: 72),
                ),
              ),
              data: (issues) {
                final shown = issues.where((i) => issueMatches(i, _search.text, label: _label)).toList();
                final filtered = _search.text.trim().isNotEmpty || _label != null;
                return RefreshIndicator(
                  onRefresh: () => ref.refresh(issueListProvider(key).future),
                  child: shown.isEmpty
                      ? ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: [
                            if (filtered)
                              const EmptyState(
                                icon: Icons.search_off_rounded,
                                title: 'No matches',
                                message: 'No issues match your filter.',
                              )
                            else
                              EmptyState(
                                icon: _open ? Icons.check_circle_outline_rounded : Icons.inbox_outlined,
                                title: _open ? 'No open issues' : 'No closed issues',
                                message: _open ? 'Nice and quiet. File one with the button below.' : null,
                              ),
                          ],
                        )
                      : ListView.separated(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: pagePadding(context).copyWith(top: Space.xs, bottom: 96),
                          itemCount: shown.length,
                          separatorBuilder: (_, _) => const SizedBox(height: Space.sm),
                          itemBuilder: (context, i) => ContentWidth(
                            child: IssueRow(
                              issue: shown[i],
                              onLabel: (l) => setState(() => _label = l),
                              onTap: () => context.go(Routes.issue(repo, shown[i].number)),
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
}
