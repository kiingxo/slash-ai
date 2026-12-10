import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../agent/agent_state.dart';
import '../pulls/pull_widgets.dart';
import '../shell/page_scaffold.dart';
import 'issues_state.dart';

class IssueDetailPage extends ConsumerStatefulWidget {
  const IssueDetailPage({super.key, required this.repo, required this.number});

  final RepoRef repo;
  final int number;

  @override
  ConsumerState<IssueDetailPage> createState() => _IssueDetailPageState();
}

class _IssueDetailPageState extends ConsumerState<IssueDetailPage> {
  final _comment = TextEditingController();
  bool _sending = false;
  bool _toggling = false;

  IssueKey get _key => (repo: widget.repo, number: widget.number);

  @override
  void initState() {
    super.initState();
    _comment.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  void _refresh() {
    ref.invalidate(issueProvider(_key));
    ref.invalidate(issueCommentsProvider(_key));
  }

  void _fixWithAgent() {
    final n = widget.number;
    final id = startAgent(
      ref,
      mode: AgentMode.build,
      prompt:
          'Fix issue #$n in ${widget.repo.fullName}. Read the issue and its comments with get_issue, find the root cause, and stage a minimal fix.',
      title: 'Fix #$n',
    );
    context.go(Routes.agentSession(id));
  }

  void _askAgent() {
    final n = widget.number;
    final id = startAgent(
      ref,
      mode: AgentMode.ask,
      prompt:
          'Triage issue #$n in ${widget.repo.fullName}. Read the issue and its comments with get_issue, explore the '
          'relevant code, and explain what is going on: likely cause, affected areas, severity, and a suggested fix approach.',
      title: 'Issue #$n',
    );
    context.go(Routes.agentSession(id));
  }

  Future<void> _send() async {
    final gh = ref.read(githubProvider);
    final text = _comment.text.trim();
    if (gh == null || text.isEmpty) return;
    setState(() => _sending = true);
    try {
      await gh.comment(widget.repo, widget.number, text);
      if (!mounted) return;
      _comment.clear();
      FocusScope.of(context).unfocus();
      ref.invalidate(issueCommentsProvider(_key));
      showToast(context, 'Comment posted', tone: Tone.success);
    } catch (e) {
      if (mounted) showToast(context, 'Couldn\'t post comment: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _toggleState(Issue issue) async {
    final closing = issue.open;
    final ok = await confirm(
      context,
      title: closing ? 'Close issue #${issue.number}?' : 'Reopen issue #${issue.number}?',
      message: closing
          ? 'The issue will be marked as closed on GitHub. You can reopen it later.'
          : 'The issue will be reopened on GitHub.',
      confirmLabel: closing ? 'Close issue' : 'Reopen',
      destructive: closing,
    );
    if (!ok || !mounted) return;
    final gh = ref.read(githubProvider);
    if (gh == null) return;
    setState(() => _toggling = true);
    try {
      await gh.setIssueState(widget.repo, widget.number, open: !closing);
      if (!mounted) return;
      _refresh();
      ref.invalidate(issueListProvider((repo: widget.repo, open: true)));
      ref.invalidate(issueListProvider((repo: widget.repo, open: false)));
      showToast(context, closing ? 'Issue closed' : 'Issue reopened', tone: Tone.success);
    } catch (e) {
      if (mounted) showToast(context, 'Couldn\'t update the issue: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _toggling = false);
    }
  }

  Future<void> _open(Issue? issue) async {
    final url = issue?.htmlUrl ?? 'https://github.com/${widget.repo.fullName}/issues/${widget.number}';
    final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    if (!ok && mounted) showToast(context, 'Couldn\'t open $url', tone: Tone.danger);
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(githubProvider) == null) {
      return const PageScaffold(title: 'Issue', showBack: true, body: GitHubSignedOut(what: 'this issue'));
    }
    final value = ref.watch(issueProvider(_key));
    final issue = value.value;
    return PageScaffold(
      title: issue?.title ?? 'Issue #${widget.number}',
      subtitle: '${widget.repo.fullName} #${widget.number}',
      showBack: true,
      actions: [
        IconButton(tooltip: 'Refresh', onPressed: _refresh, icon: const Icon(Icons.refresh_rounded)),
        IconButton(
          tooltip: 'Open on GitHub',
          onPressed: () => _open(issue),
          icon: const Icon(Icons.open_in_new_rounded),
        ),
      ],
      body: AsyncView(
        value: value,
        onRetry: _refresh,
        loading: Padding(
          padding: pagePadding(context).copyWith(top: Space.lg),
          child: const ContentWidth(child: SkeletonList(count: 4, height: 96)),
        ),
        data: (issue) => Column(
          children: [
            Expanded(
              child: RefreshIndicator(
                onRefresh: () async {
                  _refresh();
                  await ref.read(issueProvider(_key).future);
                },
                child: ListView(
                  padding: pagePadding(context).copyWith(top: Space.md, bottom: Space.xl),
                  children: [ContentWidth(child: _content(issue))],
                ),
              ),
            ),
            _composer(issue),
          ],
        ),
      ),
    );
  }

  Widget _content(Issue issue) {
    final p = context.palette;
    final comments = ref.watch(issueCommentsProvider(_key));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(issue.title, style: context.text.titleLarge?.copyWith(height: 1.25)),
              const SizedBox(height: Space.md),
              Wrap(
                spacing: Space.sm,
                runSpacing: Space.sm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Pill(
                    issue.open ? 'Open' : 'Closed',
                    tone: issue.open ? Tone.success : Tone.accent,
                    icon: issue.open ? Icons.radio_button_checked_rounded : Icons.check_circle_rounded,
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Avatar(url: issue.author.avatarUrl, name: issue.author.login, size: 20),
                      const SizedBox(width: 6),
                      Text(issue.author.login, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                    ],
                  ),
                  if (issue.updatedAt != null)
                    Text('updated ${timeAgo(issue.updatedAt)}', style: TextStyle(fontSize: 12.5, color: p.textMuted)),
                ],
              ),
              if (issue.labels.isNotEmpty) ...[
                const SizedBox(height: Space.md),
                LabelPills(issue.labels, max: 10),
              ],
            ],
          ),
        ),
        if (issue.isPullRequest) ...[
          const SizedBox(height: Space.md),
          Panel(
            radius: Radii.md,
            padding: const EdgeInsets.all(Space.md),
            onTap: () => context.go(Routes.pull(issue.repo, issue.number)),
            child: Row(
              children: [
                Icon(Icons.call_split_rounded, size: 18, color: p.accent),
                const SizedBox(width: Space.sm),
                const Expanded(child: Text('This is a pull request. Open the PR view for files and reviews.')),
                Icon(Icons.chevron_right_rounded, color: p.textFaint),
              ],
            ),
          ),
        ],
        const SizedBox(height: Space.md),
        _AgentPanel(onFix: _fixWithAgent, onAsk: _askAgent, open: issue.open),
        const SectionHeader('Description'),
        Panel(
          child: issue.body.trim().isEmpty
              ? Text('No description provided.', style: TextStyle(color: p.textFaint, fontStyle: FontStyle.italic))
              : MarkdownView(issue.body),
        ),
        SectionHeader(
          issue.comments > 0 ? 'Comments · ${issue.comments}' : 'Comments',
        ),
        AsyncView(
          value: comments,
          onRetry: () => ref.invalidate(issueCommentsProvider(_key)),
          loading: const SkeletonList(count: 2, height: 80),
          data: (list) => list.isEmpty
              ? Panel(child: Text('No comments yet.', style: TextStyle(color: p.textMuted)))
              : Column(
                  children: [
                    for (final c in list)
                      Padding(
                        padding: const EdgeInsets.only(bottom: Space.sm),
                        child: ConversationTile(comment: c, highlight: c.author.login == issue.author.login),
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _composer(Issue issue) {
    final p = context.palette;
    final hasText = _comment.text.trim().isNotEmpty;
    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: SafeArea(
        top: false,
        child: ContentWidth(
          child: Padding(
            padding: pagePadding(context).copyWith(top: Space.sm, bottom: Space.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: _comment,
                    minLines: 1,
                    maxLines: 6,
                    textInputAction: TextInputAction.newline,
                    decoration: const InputDecoration(isDense: true, hintText: 'Leave a comment…'),
                  ),
                ),
                const SizedBox(width: Space.sm),
                Tooltip(
                  message: issue.open ? 'Close issue' : 'Reopen issue',
                  child: OutlinedButton(
                    onPressed: _toggling ? null : () => _toggleState(issue),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: issue.open ? p.danger : p.success,
                      padding: const EdgeInsets.symmetric(horizontal: Space.md),
                    ),
                    child: context.isCompact
                        ? Icon(issue.open ? Icons.check_circle_outline_rounded : Icons.replay_rounded, size: 18)
                        : Text(issue.open ? 'Close' : 'Reopen'),
                  ),
                ),
                const SizedBox(width: Space.sm),
                FilledButton(
                  onPressed: _sending || !hasText ? null : _send,
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: Space.md)),
                  child: _sending
                      ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.send_rounded, size: 18),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AgentPanel extends StatelessWidget {
  const _AgentPanel({required this.onFix, required this.onAsk, required this.open});

  final VoidCallback onFix;
  final VoidCallback onAsk;
  final bool open;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final buttons = [
      FilledButton.icon(
        onPressed: onFix,
        icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
        label: const Text('Fix with agent'),
      ),
      OutlinedButton.icon(
        onPressed: onAsk,
        icon: const Icon(Icons.forum_outlined, size: 18),
        label: const Text('Ask agent'),
      ),
    ];
    return Panel(
      color: p.accentSoft,
      borderColor: p.accent.withValues(alpha: 0.35),
      padding: const EdgeInsets.all(Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 18, color: p.accent),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Text(
                  open
                      ? 'Let an agent find the root cause and stage a minimal fix for you to review.'
                      : 'This issue is closed — an agent can still dig in or explain it.',
                  style: const TextStyle(fontSize: 13, height: 1.4),
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          if (context.isCompact)
            Row(
              children: [
                Expanded(child: buttons[0]),
                const SizedBox(width: Space.sm),
                Expanded(child: buttons[1]),
              ],
            )
          else
            Wrap(spacing: Space.sm, runSpacing: Space.sm, children: buttons),
        ],
      ),
    );
  }
}
