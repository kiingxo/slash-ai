import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/net/api_error.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../shell/page_scaffold.dart';
import '../shell/workspace_picker.dart';
import 'actions_state.dart';
import 'ci_logic.dart';
import 'run_widgets.dart';

export 'run_detail_page.dart' show RunDetailPage;

const _maxContent = 1000.0;
const _pollEvery = Duration(seconds: 15);

/// GitHub Actions for the workspace repo.
class ActionsPage extends ConsumerStatefulWidget {
  const ActionsPage({super.key});

  @override
  ConsumerState<ActionsPage> createState() => _ActionsPageState();
}

class _ActionsPageState extends ConsumerState<ActionsPage> {
  RunFilter _filter = RunFilter.all;
  Timer? _poll;
  Timer? _afterDispatch;

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(_pollEvery, (_) => _tick());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _afterDispatch?.cancel();
    super.dispose();
  }

  /// Refreshes while anything is queued/running and the page is visible.
  void _tick() {
    if (!mounted || !TickerMode.of(context)) return;
    final repo = ref.read(workspaceProvider)?.ref;
    if (repo == null) return;
    final runs = ref.read(runsProvider(repo)).value;
    if (runs != null && runs.any((r) => isActive(r.status))) {
      ref.invalidate(runsProvider(repo));
    }
  }

  Future<void> _runWorkflow(Workspace ws) async {
    final dispatched = await showModalBottomSheet<String>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => _DispatchSheet(workspace: ws),
    );
    if (dispatched == null || !mounted) return;
    showToast(context, 'Dispatched $dispatched on ${ws.branch}', tone: Tone.success);
    // New runs take a few seconds to show up in the API.
    _afterDispatch?.cancel();
    _afterDispatch = Timer(const Duration(seconds: 4), () {
      if (mounted) ref.invalidate(runsProvider(ws.ref));
    });
  }

  @override
  Widget build(BuildContext context) {
    final gh = ref.watch(githubProvider);
    final ws = ref.watch(workspaceProvider);

    if (gh == null) {
      return PageScaffold(
        title: 'CI',
        body: EmptyState(
          icon: Icons.link_rounded,
          title: 'Connect GitHub',
          message: 'Sign in to see workflow runs, logs and AI failure diagnosis.',
          action: FilledButton(onPressed: () => context.push(Routes.settings), child: const Text('Open settings')),
        ),
      );
    }
    if (ws == null) {
      return PageScaffold(
        title: 'CI',
        body: EmptyState(
          icon: Icons.play_circle_outline_rounded,
          title: 'Pick a workspace',
          message: 'Choose a repository to see its GitHub Actions runs.',
          action: FilledButton(onPressed: () => showWorkspacePicker(context), child: const Text('Choose repository')),
        ),
      );
    }

    final runs = ref.watch(runsProvider(ws.ref));
    final refreshing = runs.isLoading && runs.hasValue;
    return PageScaffold(
      title: 'CI',
      subtitle: '${ws.ref.fullName} · ${ws.branch}',
      actions: [
        if (refreshing)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else
          IconButton(
            tooltip: 'Refresh',
            onPressed: () => ref.invalidate(runsProvider(ws.ref)),
            icon: const Icon(Icons.refresh_rounded),
          ),
        if (!context.isCompact)
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: FilledButton.icon(
              onPressed: () => _runWorkflow(ws),
              icon: const Icon(Icons.play_arrow_rounded, size: 18),
              label: const Text('Run workflow'),
            ),
          ),
      ],
      floatingActionButton: context.isCompact
          ? FloatingActionButton.extended(
              onPressed: () => _runWorkflow(ws),
              icon: const Icon(Icons.play_arrow_rounded),
              label: const Text('Run workflow'),
            )
          : null,
      body: AsyncView(
        value: runs,
        onRetry: () => ref.invalidate(runsProvider(ws.ref)),
        loading: const Padding(padding: EdgeInsets.all(Space.lg), child: SkeletonList(count: 8, height: 72)),
        data: (all) => RefreshIndicator(
          onRefresh: () => ref.refresh(runsProvider(ws.ref).future),
          child: _RunsBody(
            runs: all,
            workspace: ws,
            filter: _filter,
            onFilter: (f) => setState(() => _filter = f),
          ),
        ),
      ),
    );
  }
}

class _RunsBody extends StatelessWidget {
  const _RunsBody({required this.runs, required this.workspace, required this.filter, required this.onFilter});

  final List<WorkflowRun> runs;
  final Workspace workspace;
  final RunFilter filter;
  final ValueChanged<RunFilter> onFilter;

  void _open(BuildContext context, WorkflowRun r) => context.go(Routes.run(workspace.ref, r.id));

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    if (runs.isEmpty) {
      return ListView(
        children: const [
          SizedBox(height: 80),
          EmptyState(
            icon: Icons.play_circle_outline_rounded,
            title: 'No workflow runs yet',
            message: 'Add a workflow under .github/workflows to start running CI on this repository.',
          ),
        ],
      );
    }
    final visible = filterRuns(runs, filter, branch: workspace.branch);
    final failing = runs.where((r) => r.status == RunStatus.failure).length;
    final onBranch = runs.where((r) => r.branch == workspace.branch).length;
    final active = runs.where((r) => isActive(r.status)).length;

    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _maxContent),
        child: ListView.separated(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            context.isCompact ? Space.md : Space.xl,
            Space.sm,
            context.isCompact ? Space.md : Space.xl,
            96,
          ),
          itemCount: visible.length + 2,
          separatorBuilder: (_, i) => SizedBox(height: i < 2 ? 0 : 6),
          itemBuilder: (context, i) {
            if (i == 0) {
              return HealthStrip(health: RunHealth.from(runs), onOpen: (r) => _open(context, r));
            }
            if (i == 1) {
              return Padding(
                padding: const EdgeInsets.only(top: Space.md, bottom: Space.sm),
                child: Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: SegmentedButton<RunFilter>(
                          showSelectedIcon: false,
                          style: const ButtonStyle(visualDensity: VisualDensity.compact),
                          segments: [
                            ButtonSegment(value: RunFilter.all, label: Text('All ${runs.length}')),
                            ButtonSegment(value: RunFilter.failing, label: Text('Failing $failing')),
                            ButtonSegment(value: RunFilter.branch, label: Text('This branch $onBranch')),
                          ],
                          selected: {filter},
                          onSelectionChanged: (s) => onFilter(s.first),
                        ),
                      ),
                    ),
                    if (active > 0) ...[
                      const SizedBox(width: Space.sm),
                      Tooltip(
                        message: 'Auto-refreshing every ${_pollEvery.inSeconds}s',
                        child: Pill('$active live', tone: Tone.warning, icon: Icons.bolt_rounded),
                      ),
                    ],
                  ],
                ),
              );
            }
            if (visible.isEmpty) {
              return Padding(
                padding: const EdgeInsets.all(Space.xl),
                child: Text(
                  filter == RunFilter.failing ? 'Nothing failing. Nice.' : 'No recent runs on ${workspace.branch}.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: p.textMuted),
                ),
              );
            }
            final r = visible[i - 2];
            return RunTile(run: r, onTap: () => _open(context, r));
          },
        ),
      ),
    );
  }
}

/// Lists workflows and dispatches the chosen one on the workspace branch.
class _DispatchSheet extends ConsumerStatefulWidget {
  const _DispatchSheet({required this.workspace});

  final Workspace workspace;

  @override
  ConsumerState<_DispatchSheet> createState() => _DispatchSheetState();
}

class _DispatchSheetState extends ConsumerState<_DispatchSheet> {
  int? _busy;
  String? _error;

  Future<void> _dispatch(Workflow w) async {
    final ws = widget.workspace;
    final ok = await confirm(
      context,
      title: 'Run ${w.name}?',
      message: 'Triggers a workflow_dispatch run of ${w.path} on ${ws.branch} in ${ws.ref.fullName}.',
      confirmLabel: 'Run',
    );
    if (!ok || !mounted) return;
    setState(() {
      _busy = w.id;
      _error = null;
    });
    try {
      await ref.read(githubProvider)!.dispatch(ws.ref, w.id, ref: ws.branch);
      if (mounted) Navigator.pop(context, w.name);
    } on ApiError catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = null;
        _error = e.status == 422
            ? '${w.name} can’t be started manually — add an `on: workflow_dispatch` trigger to ${w.path}.\n\nGitHub said: ${e.message}'
            : e.message;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = null;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final ws = widget.workspace;
    final workflows = ref.watch(workflowsProvider(ws.ref));
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      maxChildSize: 0.9,
      builder: (context, scroll) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Run workflow', style: context.text.titleMedium),
                const SizedBox(height: 4),
                Text.rich(
                  TextSpan(children: [
                    const TextSpan(text: 'Runs on '),
                    TextSpan(text: ws.branch, style: SlashTheme.mono(size: 12.5, color: p.text)),
                    const TextSpan(text: '. Only workflows with a workflow_dispatch trigger accept manual runs.'),
                  ]),
                  style: TextStyle(fontSize: 12.5, color: p.textMuted, height: 1.4),
                ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.sm),
              child: Panel(
                padding: const EdgeInsets.all(Space.md),
                color: p.danger.withValues(alpha: 0.08),
                borderColor: p.danger.withValues(alpha: 0.4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline_rounded, size: 18, color: p.danger),
                    const SizedBox(width: Space.sm),
                    Expanded(child: SelectableText(_error!, style: TextStyle(fontSize: 13, color: p.text, height: 1.4))),
                  ],
                ),
              ),
            ),
          Expanded(
            child: AsyncView(
              value: workflows,
              onRetry: () => ref.invalidate(workflowsProvider(ws.ref)),
              data: (list) {
                if (list.isEmpty) {
                  return const EmptyState(
                    icon: Icons.description_outlined,
                    title: 'No workflows',
                    message: 'This repository has no GitHub Actions workflows.',
                  );
                }
                return ListView.builder(
                  controller: scroll,
                  padding: const EdgeInsets.fromLTRB(Space.sm, 0, Space.sm, Space.lg),
                  itemCount: list.length,
                  itemBuilder: (context, i) {
                    final w = list[i];
                    final enabled = w.state == 'active';
                    return ListTile(
                      enabled: enabled && _busy == null,
                      leading: Icon(Icons.account_tree_outlined, color: enabled ? p.accent : p.textFaint),
                      title: Text(w.name),
                      subtitle: Text(
                        enabled ? w.path : '${w.path} · ${w.state.replaceAll('_', ' ')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SlashTheme.mono(size: 11.5, color: p.textMuted),
                      ),
                      trailing: _busy == w.id
                          ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                          : Icon(Icons.play_arrow_rounded, color: enabled ? p.textMuted : p.textFaint),
                      onTap: () => _dispatch(w),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
