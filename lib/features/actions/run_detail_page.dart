import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../shell/page_scaffold.dart';
import 'actions_state.dart';
import 'ci_logic.dart';
import 'diagnosis_panel.dart';
import 'log_viewer.dart';
import 'run_widgets.dart';

/// One workflow run: header, AI diagnosis, jobs and steps.
class RunDetailPage extends ConsumerStatefulWidget {
  const RunDetailPage({super.key, required this.repo, required this.runId, this.autoDiagnose = false});

  final RepoRef repo;
  final int runId;

  /// Kick off AI diagnosis on open (failed runs only).
  final bool autoDiagnose;

  @override
  ConsumerState<RunDetailPage> createState() => _RunDetailPageState();
}

class _RunDetailPageState extends ConsumerState<RunDetailPage> {
  Timer? _poll;
  bool _acting = false;

  RunKey get _key => (repo: widget.repo, runId: widget.runId);

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted || !TickerMode.of(context)) return;
      final run = ref.read(runProvider(_key)).value;
      if (run != null && isActive(run.status)) _refresh();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _refresh() {
    ref.invalidate(runProvider(_key));
    ref.invalidate(jobsProvider(_key));
  }

  Future<void> _act({
    required String title,
    required String message,
    required String confirmLabel,
    required String done,
    required Future<void> Function() action,
    bool destructive = false,
  }) async {
    final ok = await confirm(context, title: title, message: message, confirmLabel: confirmLabel, destructive: destructive);
    if (!ok || !mounted) return;
    setState(() => _acting = true);
    try {
      await action();
      if (!mounted) return;
      showToast(context, done, tone: Tone.success);
      _refresh();
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final gh = ref.watch(githubProvider);
    final run = ref.watch(runProvider(_key));
    final jobs = ref.watch(jobsProvider(_key));
    final r = run.value;

    return PageScaffold(
      title: r == null ? 'Run #${widget.runId}' : '${r.name} #${r.runNumber}',
      subtitle: widget.repo.fullName,
      showBack: true,
      actions: [
        IconButton(tooltip: 'Refresh', onPressed: _refresh, icon: const Icon(Icons.refresh_rounded)),
        if (r?.htmlUrl != null)
          IconButton(
            tooltip: 'Open on GitHub',
            onPressed: () => launchUrl(Uri.parse(r!.htmlUrl!), mode: LaunchMode.externalApplication),
            icon: const Icon(Icons.open_in_new_rounded),
          ),
      ],
      body: gh == null
          ? const EmptyState(icon: Icons.link_rounded, title: 'Connect GitHub', message: 'Sign in from Settings to view this run.')
          : AsyncView(
              value: run,
              onRetry: _refresh,
              loading: const Padding(padding: EdgeInsets.all(Space.lg), child: SkeletonList(count: 5, height: 64)),
              data: (r) => RefreshIndicator(
                onRefresh: () async {
                  _refresh();
                  await ref.read(runProvider(_key).future);
                },
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1000),
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: EdgeInsets.fromLTRB(
                        context.isCompact ? Space.md : Space.xl,
                        Space.sm,
                        context.isCompact ? Space.md : Space.xl,
                        Space.xxl,
                      ),
                      children: [
                        _RunHeader(run: r, jobs: jobs.value, busy: _acting, onAction: _actions(r)),
                        if (r.status == RunStatus.failure) ...[
                          const SizedBox(height: Space.md),
                          DiagnosisPanel(repo: widget.repo, run: r, jobs: jobs.value, autoStart: widget.autoDiagnose),
                        ],
                        SectionHeader(
                          'Jobs',
                          trailing: jobs.value == null
                              ? null
                              : Text(
                                  '${jobs.value!.length}',
                                  style: TextStyle(fontSize: 12, color: context.palette.textFaint),
                                ),
                        ),
                        AsyncView(
                          value: jobs,
                          onRetry: () => ref.invalidate(jobsProvider(_key)),
                          loading: const SkeletonList(count: 3, height: 52),
                          data: (list) => list.isEmpty
                              ? Padding(
                                  padding: const EdgeInsets.all(Space.xl),
                                  child: Text(
                                    'No jobs yet.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(color: context.palette.textMuted),
                                  ),
                                )
                              : Column(
                                  children: [
                                    for (final j in list)
                                      Padding(
                                        padding: const EdgeInsets.only(bottom: 6),
                                        child: _JobCard(
                                          job: j,
                                          initiallyExpanded: j.status == RunStatus.failure || list.length == 1,
                                          onLogs: () => showJobLog(context, repo: widget.repo, job: j),
                                        ),
                                      ),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
    );
  }

  List<Widget> _actions(WorkflowRun r) {
    final gh = ref.read(githubProvider)!;
    final repo = widget.repo;
    return [
      if (isActive(r.status))
        OutlinedButton.icon(
          onPressed: _acting
              ? null
              : () => _act(
                  title: 'Cancel run?',
                  message: 'Stops ${r.name} #${r.runNumber} on ${r.branch}. Jobs in progress are terminated.',
                  confirmLabel: 'Cancel run',
                  destructive: true,
                  done: 'Cancellation requested',
                  action: () => gh.cancelRun(repo, r.id),
                ),
          icon: const Icon(Icons.stop_circle_outlined, size: 18),
          label: const Text('Cancel'),
        ),
      if (r.status == RunStatus.failure)
        FilledButton.tonalIcon(
          onPressed: _acting
              ? null
              : () => _act(
                  title: 'Re-run failed jobs?',
                  message: 'Re-runs only the failed jobs (and their dependents) of ${r.name} #${r.runNumber}.',
                  confirmLabel: 'Re-run failed',
                  done: 'Re-running failed jobs',
                  action: () => gh.rerun(repo, r.id, failedOnly: true),
                ),
          icon: const Icon(Icons.replay_rounded, size: 18),
          label: const Text('Re-run failed'),
        ),
      if (!isActive(r.status))
        OutlinedButton.icon(
          onPressed: _acting
              ? null
              : () => _act(
                  title: 'Re-run all jobs?',
                  message: 'Starts a new attempt of every job in ${r.name} #${r.runNumber}.',
                  confirmLabel: 'Re-run all',
                  done: 'Re-running all jobs',
                  action: () => gh.rerun(repo, r.id, failedOnly: false),
                ),
          icon: const Icon(Icons.restart_alt_rounded, size: 18),
          label: const Text('Re-run all'),
        ),
    ];
  }
}

class _RunHeader extends StatelessWidget {
  const _RunHeader({required this.run, required this.jobs, required this.busy, required this.onAction});

  final WorkflowRun run;
  final List<Job>? jobs;
  final bool busy;
  final List<Widget> onAction;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final tone = runTone(run.status);
    final dur = run.duration;
    final failedJobs = jobs?.where((j) => j.status == RunStatus.failure).length ?? 0;
    final meta = TextStyle(fontSize: 12.5, color: p.textMuted);
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              RunStatusIcon(run.status, size: 22),
              const SizedBox(width: Space.sm),
              Pill(runLabel(run.status), tone: tone),
              if (failedJobs > 0) ...[
                const SizedBox(width: 6),
                Pill('$failedJobs job${failedJobs == 1 ? '' : 's'} failed', tone: Tone.danger),
              ],
              const Spacer(),
              if (busy) const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ),
          const SizedBox(height: Space.md),
          SelectableText(
            run.title.isEmpty ? run.name : run.title,
            style: context.text.titleMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: Space.sm),
          Wrap(
            spacing: Space.md,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Pill(run.branch, icon: Icons.call_split_rounded),
              if (run.headSha.isNotEmpty)
                InkWell(
                  onTap: () => copyToClipboard(context, run.headSha, label: 'Commit SHA copied'),
                  child: Text(
                    run.headSha.substring(0, run.headSha.length < 7 ? run.headSha.length : 7),
                    style: SlashTheme.mono(size: 12, color: p.accent),
                  ),
                ),
              Text(run.event.replaceAll('_', ' '), style: meta),
              if (run.actor != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Avatar(url: run.actor!.avatarUrl, name: run.actor!.login, size: 18),
                    const SizedBox(width: 5),
                    Text(run.actor!.login, style: meta),
                  ],
                ),
              if (dur != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.timer_outlined, size: 14, color: p.textFaint),
                    const SizedBox(width: 3),
                    Text(isActive(run.status) ? 'running ${formatDuration(DateTime.now().difference(run.createdAt!))}' : formatDuration(dur), style: meta),
                  ],
                ),
              Text(timeAgo(run.createdAt), style: meta),
            ],
          ),
          if (onAction.isNotEmpty) ...[
            const SizedBox(height: Space.md),
            Wrap(spacing: Space.sm, runSpacing: Space.sm, children: onAction),
          ],
        ],
      ),
    );
  }
}

class _JobCard extends StatefulWidget {
  const _JobCard({required this.job, required this.initiallyExpanded, required this.onLogs});

  final Job job;
  final bool initiallyExpanded;
  final VoidCallback onLogs;

  @override
  State<_JobCard> createState() => _JobCardState();
}

class _JobCardState extends State<_JobCard> {
  late bool _open = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final j = widget.job;
    final dur = jobDuration(j);
    return Panel(
      padding: EdgeInsets.zero,
      radius: Radii.md,
      borderColor: j.status == RunStatus.failure ? p.danger.withValues(alpha: 0.35) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: j.steps.isEmpty ? widget.onLogs : () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.xs, Space.sm),
              child: Row(
                children: [
                  RunStatusIcon(j.status),
                  const SizedBox(width: Space.md),
                  Expanded(
                    child: Text(j.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  if (dur != null)
                    Text(formatDuration(dur), style: TextStyle(fontSize: 12, color: p.textMuted)),
                  const SizedBox(width: Space.xs),
                  TextButton.icon(
                    onPressed: widget.onLogs,
                    icon: const Icon(Icons.notes_rounded, size: 16),
                    label: const Text('Logs'),
                  ),
                  if (j.steps.isNotEmpty)
                    AnimatedRotation(
                      turns: _open ? 0.5 : 0,
                      duration: Motion.fast,
                      child: Icon(Icons.expand_more_rounded, color: p.textFaint),
                    ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: Motion.fast,
            curve: Motion.curve,
            alignment: Alignment.topCenter,
            child: !_open || j.steps.isEmpty
                ? const SizedBox(width: double.infinity)
                : Container(
                    decoration: BoxDecoration(border: Border(top: BorderSide(color: p.border))),
                    padding: const EdgeInsets.symmetric(vertical: Space.xs),
                    child: Column(
                      children: [
                        for (final s in j.steps)
                          InkWell(
                            onTap: widget.onLogs,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 5),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 22,
                                    child: Text(
                                      '${s.number}',
                                      style: SlashTheme.mono(size: 11, color: p.textFaint),
                                    ),
                                  ),
                                  RunStatusIcon(s.status, size: 15),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: Text(
                                      s.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: s.status == RunStatus.failure
                                            ? p.danger
                                            : s.status == RunStatus.skipped
                                            ? p.textFaint
                                            : p.text,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    runLabel(s.status).toLowerCase(),
                                    style: TextStyle(fontSize: 11.5, color: p.textFaint),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
