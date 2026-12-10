import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_client.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../agent/agent_state.dart';
import '../shell/page_scaffold.dart';
import 'ai_review_tab.dart';
import 'pull_actions.dart';
import 'pull_files_tab.dart';
import 'pull_widgets.dart';
import 'pulls_state.dart';

class PullDetailPage extends ConsumerStatefulWidget {
  const PullDetailPage({super.key, required this.repo, required this.number, required this.autoReview});

  final RepoRef repo;
  final int number;

  /// Start an AI review as soon as the PR loads.
  final bool autoReview;

  @override
  ConsumerState<PullDetailPage> createState() => _PullDetailPageState();
}

class _PullDetailPageState extends ConsumerState<PullDetailPage> with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: 3, vsync: this);
  bool _autoStarted = false;

  PullKey get _key => (repo: widget.repo, number: widget.number);

  @override
  void initState() {
    super.initState();
    if (widget.autoReview) _tabs.index = 2;
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  void _maybeAutoReview() {
    if (!widget.autoReview || _autoStarted) return;
    _autoStarted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) startAiReview(context, ref, _key);
    });
  }

  Future<void> _runAiReview() async {
    _tabs.animateTo(2);
    await startAiReview(context, ref, _key);
  }

  void _discuss() {
    final id = startAgent(
      ref,
      mode: AgentMode.ask,
      prompt:
          'Review pull request #${widget.number} in ${widget.repo.fullName}. Read the PR, its changed files and '
          'discussion, summarise what it does, call out risks or bugs, and then answer my follow-up questions.',
      title: 'PR #${widget.number}',
    );
    context.go(Routes.agentSession(id));
  }

  Future<void> _openOnGitHub(PullRequest? pr) async {
    final url = pr?.htmlUrl ?? 'https://github.com/${widget.repo.fullName}/pull/${widget.number}';
    final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    if (!ok && mounted) showToast(context, 'Couldn\'t open $url', tone: Tone.danger);
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(githubProvider) == null) {
      return const PageScaffold(title: 'Pull request', showBack: true, body: GitHubSignedOut(what: 'this pull request'));
    }
    final value = ref.watch(pullProvider(_key));
    final ai = ref.watch(aiReviewProvider(_key));
    final pr = value.value;
    if (pr != null) _maybeAutoReview();
    final aiCount = ai.review?.comments.length;

    return PageScaffold(
      title: pr?.title ?? 'Pull request #${widget.number}',
      subtitle: '${widget.repo.fullName} #${widget.number}',
      showBack: true,
      actions: [
        IconButton(
          tooltip: 'Refresh',
          onPressed: () => refreshPull(ref, _key),
          icon: const Icon(Icons.refresh_rounded),
        ),
        IconButton(
          tooltip: 'Open on GitHub',
          onPressed: () => _openOnGitHub(pr),
          icon: const Icon(Icons.open_in_new_rounded),
        ),
      ],
      bottom: Align(
        alignment: context.isCompact ? Alignment.center : Alignment.centerLeft,
        child: TabBar(
          controller: _tabs,
          isScrollable: !context.isCompact,
          tabAlignment: context.isCompact ? TabAlignment.fill : TabAlignment.start,
          padding: context.isCompact ? null : const EdgeInsets.symmetric(horizontal: Space.lg),
          tabs: [
            const Tab(text: 'Overview'),
            Tab(text: pr == null || pr.changedFiles == 0 ? 'Files' : 'Files ${pr.changedFiles}'),
            Tab(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (ai.status == AiReviewStatus.running)
                    const SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.8))
                  else
                    const Icon(Icons.auto_awesome_rounded, size: 15),
                  const SizedBox(width: 6),
                  Text(aiCount == null ? 'AI review' : 'AI · $aiCount'),
                ],
              ),
            ),
          ],
        ),
      ),
      body: AsyncView(
        value: value,
        onRetry: () => refreshPull(ref, _key),
        loading: Padding(
          padding: pagePadding(context).copyWith(top: Space.lg),
          child: const ContentWidth(child: SkeletonList(count: 4, height: 96)),
        ),
        data: (pr) => TabBarView(
          controller: _tabs,
          children: [
            _Overview(
              pr: pr,
              pullKey: _key,
              onAiReview: _runAiReview,
              onDiscuss: _discuss,
            ),
            PullFilesTab(pullKey: _key),
            AiReviewTab(pullKey: _key),
          ],
        ),
      ),
    );
  }
}

class _Overview extends ConsumerWidget {
  const _Overview({required this.pr, required this.pullKey, required this.onAiReview, required this.onDiscuss});

  final PullRequest pr;
  final PullKey pullKey;
  final VoidCallback onAiReview;
  final VoidCallback onDiscuss;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final conversation = ref.watch(pullConversationProvider(pullKey));
    final aiRunning = ref.watch(aiReviewProvider(pullKey).select((s) => s.status == AiReviewStatus.running));
    final open = pr.state == PrState.open || pr.state == PrState.draft;

    return RefreshIndicator(
      onRefresh: () async {
        refreshPull(ref, pullKey);
        await ref.read(pullProvider(pullKey).future);
      },
      child: ListView(
        padding: pagePadding(context).copyWith(top: Space.md, bottom: Space.xxl),
        children: [
          ContentWidth(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Header(pr: pr),
                const SizedBox(height: Space.md),
                Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  children: [
                    FilledButton.icon(
                      onPressed: aiRunning ? null : onAiReview,
                      icon: aiRunning
                          ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.auto_awesome_rounded, size: 18),
                      label: Text(aiRunning ? 'Reviewing…' : 'AI review'),
                    ),
                    if (open)
                      OutlinedButton.icon(
                        onPressed: () => showReviewSheet(context, pullKey),
                        icon: const Icon(Icons.rate_review_outlined, size: 18),
                        label: const Text('Review'),
                      ),
                    if (pr.state == PrState.open)
                      OutlinedButton.icon(
                        onPressed: () => mergePull(context, ref, pr),
                        icon: const Icon(Icons.merge_rounded, size: 18),
                        label: const Text('Merge'),
                      ),
                    OutlinedButton.icon(
                      onPressed: onDiscuss,
                      icon: const Icon(Icons.forum_outlined, size: 18),
                      label: const Text('Discuss with agent'),
                    ),
                  ],
                ),
                if (open) ...[
                  const SizedBox(height: Space.sm),
                  Wrap(
                    spacing: Space.xs,
                    children: [
                      TextButton.icon(
                        onPressed: () => showReviewSheet(context, pullKey, initial: ReviewEvent.approve),
                        icon: Icon(Icons.check_circle_outline_rounded, size: 16, color: p.success),
                        label: const Text('Approve'),
                      ),
                      TextButton.icon(
                        onPressed: () => showReviewSheet(context, pullKey, initial: ReviewEvent.requestChanges),
                        icon: Icon(Icons.block_rounded, size: 16, color: p.danger),
                        label: const Text('Request changes'),
                      ),
                    ],
                  ),
                ],
                const SectionHeader('Description'),
                Panel(
                  child: pr.body.trim().isEmpty
                      ? Text('No description provided.', style: TextStyle(color: p.textFaint, fontStyle: FontStyle.italic))
                      : MarkdownView(pr.body),
                ),
                const SectionHeader('Conversation'),
                AsyncView(
                  value: conversation,
                  onRetry: () => ref.invalidate(pullConversationProvider(pullKey)),
                  loading: const SkeletonList(count: 2, height: 80),
                  data: (comments) => comments.isEmpty
                      ? Panel(child: Text('No reviews or comments yet.', style: TextStyle(color: p.textMuted)))
                      : Column(
                          children: [
                            for (final c in comments)
                              Padding(
                                padding: const EdgeInsets.only(bottom: Space.sm),
                                child: ConversationTile(comment: c, highlight: c.author.login == pr.author.login),
                              ),
                          ],
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.pr});

  final PullRequest pr;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget branch(String name) => Container(
      constraints: const BoxConstraints(maxWidth: 240),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: p.raised,
        borderRadius: const BorderRadius.all(Radii.sm),
        border: Border.all(color: p.border),
      ),
      child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: SlashTheme.mono(size: 11.5, color: p.text)),
    );
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(pr.title, style: context.text.titleLarge?.copyWith(height: 1.25)),
          const SizedBox(height: Space.md),
          Wrap(
            spacing: Space.sm,
            runSpacing: Space.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              PrStatePill(pr.state),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Avatar(url: pr.author.avatarUrl, name: pr.author.login, size: 20),
                  const SizedBox(width: 6),
                  Text(pr.author.login, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                ],
              ),
              if (pr.updatedAt != null)
                Text('updated ${timeAgo(pr.updatedAt)}', style: TextStyle(fontSize: 12.5, color: p.textMuted)),
            ],
          ),
          const SizedBox(height: Space.md),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              branch(pr.headRef),
              Icon(Icons.arrow_forward_rounded, size: 14, color: p.textFaint),
              branch(pr.baseRef),
              const SizedBox(width: Space.sm),
              DiffStat(additions: pr.additions, deletions: pr.deletions),
              Text(
                '${pr.changedFiles} file${pr.changedFiles == 1 ? '' : 's'}',
                style: TextStyle(fontSize: 12.5, color: p.textMuted),
              ),
            ],
          ),
          if (pr.labels.isNotEmpty || pr.requestedReviewers.isNotEmpty) ...[
            const SizedBox(height: Space.md),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                LabelPills(pr.labels, max: 8),
                for (final r in pr.requestedReviewers) Pill('@$r', icon: Icons.visibility_outlined),
              ],
            ),
          ],
          if (pr.mergeable == false && pr.state == PrState.open) ...[
            const SizedBox(height: Space.md),
            Row(
              children: [
                Icon(Icons.warning_amber_rounded, size: 16, color: p.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('Has conflicts with ${pr.baseRef}', style: TextStyle(color: p.warning, fontSize: 13)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
