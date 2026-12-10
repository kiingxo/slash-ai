import 'package:flutter/material.dart' hide Notification;
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../commands/palette.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../agent/agent_state.dart';
import '../agent/agent_widgets.dart';
import '../changes/changes_state.dart';
import '../shell/page_scaffold.dart';
import '../shell/workspace_picker.dart';

final reviewRequestsProvider = FutureProvider.autoDispose<List<PullRequest>>((ref) async {
  final gh = ref.watch(githubProvider);
  if (gh == null) return const [];
  return gh.searchPulls('is:open is:pr review-requested:@me archived:false');
});

final myPullsProvider = FutureProvider.autoDispose<List<PullRequest>>((ref) async {
  final gh = ref.watch(githubProvider);
  if (gh == null) return const [];
  return gh.searchPulls('is:open is:pr author:@me archived:false');
});

final workspaceRunsProvider = FutureProvider.autoDispose<List<WorkflowRun>>((ref) async {
  final gh = ref.watch(githubProvider);
  final ws = ref.watch(workspaceProvider);
  if (gh == null || ws == null) return const [];
  return gh.runs(ws.ref, perPage: 8);
});

final inboxProvider = FutureProvider.autoDispose<List<Notification>>((ref) async {
  final gh = ref.watch(githubProvider);
  if (gh == null) return const [];
  return gh.notifications();
});

Tone runTone(RunStatus s) => switch (s) {
  RunStatus.success => Tone.success,
  RunStatus.failure => Tone.danger,
  RunStatus.running || RunStatus.queued => Tone.warning,
  _ => Tone.neutral,
};

String _greeting(DateTime now) => switch (now.hour) {
  < 5 => 'Working late',
  < 12 => 'Good morning',
  < 18 => 'Good afternoon',
  _ => 'Good evening',
};

/// "Today": everything that needs attention across code, CI and servers.
class HomePage extends ConsumerWidget {
  const HomePage({super.key});

  Future<void> _refresh(WidgetRef ref) async {
    ref
      ..invalidate(reviewRequestsProvider)
      ..invalidate(myPullsProvider)
      ..invalidate(workspaceRunsProvider)
      ..invalidate(inboxProvider);
    await ref.read(reviewRequestsProvider.future).catchError((_) => const <PullRequest>[]);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(githubSessionProvider).value;
    final ai = ref.watch(aiSettingsProvider).value;
    final ws = ref.watch(workspaceProvider);
    final staged = ref.watch(stagedCountProvider);
    final p = context.palette;

    final cards = <Widget>[
      if (session != null) const _ReviewCard(),
      if (ws != null) const _CiCard(),
      const _ServersCard(),
      if (session != null) const _MyPullsCard(),
      const _SessionsCard(),
      if (session != null) const _InboxCard(),
    ];

    return PageScaffold(
      title: 'Today',
      actions: [
        IconButton(tooltip: 'Settings', icon: const Icon(Icons.settings_outlined), onPressed: () => context.push(Routes.settings)),
      ],
      body: RefreshIndicator(
        onRefresh: () => _refresh(ref),
        child: LayoutBuilder(
          builder: (context, box) {
            final columns = box.maxWidth >= Breakpoints.expanded ? 3 : box.maxWidth >= 760 ? 2 : 1;
            return ListView(
              padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
              children: [
                Text(
                  '${_greeting(DateTime.now())}${session == null ? '' : ', ${session.user.display.split(' ').first}'}',
                  style: context.text.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: Space.xs),
                Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (session != null) const WorkspaceChip(),
                    if (staged > 0)
                      ActionChip(
                        avatar: Icon(Icons.layers_rounded, size: 16, color: p.accent),
                        label: Text('$staged staged'),
                        onPressed: () => context.push(Routes.changes),
                      ),
                  ],
                ),
                if (session == null || !(ai?.isReady ?? false)) ...[
                  const SizedBox(height: Space.md),
                  _SetupBanner(needsAi: !(ai?.isReady ?? false), needsGitHub: session == null),
                ],
                const SizedBox(height: Space.lg),
                const _AskBar(),
                const SizedBox(height: Space.md),
                const _QuickActions(),
                const SizedBox(height: Space.lg),
                _Grid(columns: columns, children: cards),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Grid extends StatelessWidget {
  const _Grid({required this.columns, required this.children});

  final int columns;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (columns == 1) {
      return Column(
        children: [
          for (final (i, c) in children.indexed)
            Padding(padding: const EdgeInsets.only(bottom: Space.md), child: _animate(c, i)),
        ],
      );
    }
    final cols = List.generate(columns, (_) => <Widget>[]);
    for (final (i, c) in children.indexed) {
      cols[i % columns].add(Padding(padding: const EdgeInsets.only(bottom: Space.md), child: _animate(c, i)));
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (i, col) in cols.indexed) ...[
          if (i > 0) const SizedBox(width: Space.md),
          Expanded(child: Column(children: col)),
        ],
      ],
    );
  }

  Widget _animate(Widget c, int i) =>
      c.animate().fadeIn(duration: 260.ms, delay: (40 * i).ms).slideY(begin: 0.03, end: 0, curve: Motion.curve);
}

class _SetupBanner extends StatelessWidget {
  const _SetupBanner({required this.needsAi, required this.needsGitHub});

  final bool needsAi;
  final bool needsGitHub;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      color: p.accentSoft,
      borderColor: p.accent.withValues(alpha: 0.35),
      child: Row(
        children: [
          Icon(Icons.bolt_rounded, color: p.accent),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Text(switch ((needsAi, needsGitHub)) {
              (true, true) => 'Connect an AI model and sign in to GitHub to unlock everything.',
              (true, false) => 'Connect an AI model to unlock agents, reviews and diagnosis.',
              _ => 'Sign in to GitHub to work with your repositories.',
            }),
          ),
          TextButton(onPressed: () => context.push(Routes.settings), child: const Text('Set up')),
        ],
      ),
    );
  }
}

class _AskBar extends ConsumerStatefulWidget {
  const _AskBar();

  @override
  ConsumerState<_AskBar> createState() => _AskBarState();
}

class _AskBarState extends ConsumerState<_AskBar> {
  AgentMode _mode = AgentMode.build;

  @override
  Widget build(BuildContext context) {
    return Panel(
      padding: const EdgeInsets.all(Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ModePicker(value: _mode, onChanged: (m) => setState(() => _mode = m)),
          const SizedBox(height: Space.sm),
          Composer(
            hint: 'Ask Slash to build, explain or fix something…  (/ for commands)',
            onSubmit: (text) {
              if (ref.read(llmProvider) == null) {
                showToast(context, 'Add an AI provider in Settings first.', tone: Tone.warning);
                return;
              }
              final id = startAgent(ref, mode: _mode, prompt: text);
              context.go(Routes.agentSession(id));
            },
            onCommand: (text) => runInput(context, ref, text),
          ),
        ],
      ),
    );
  }
}

class _QuickActions extends ConsumerWidget {
  const _QuickActions();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final actions = [
      (Icons.search_rounded, 'Command palette', () => showCommandPalette(context)),
      (Icons.code_rounded, 'Browse code', () => context.go(Routes.code)),
      (Icons.merge_type_rounded, 'Pull requests', () => context.go(Routes.pulls)),
      (Icons.play_circle_outline_rounded, 'Actions', () => context.go(Routes.actions)),
      (Icons.terminal_rounded, 'Servers', () => context.go(Routes.ops)),
      (Icons.insights_rounded, 'Insights', () => context.go(Routes.insights)),
    ];
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: actions.length,
        separatorBuilder: (_, _) => const SizedBox(width: Space.sm),
        itemBuilder: (context, i) {
          final (icon, label, onTap) = actions[i];
          return ActionChip(avatar: Icon(icon, size: 16), label: Text(label), onPressed: onTap);
        },
      ),
    );
  }
}

/// Card shell with a title, count, "see all" and body.
class _Card extends StatelessWidget {
  const _Card({required this.title, required this.icon, required this.child, this.count, this.onMore});

  final String title;
  final IconData icon;
  final Widget child;
  final int? count;
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.xs, Space.xs),
            child: Row(
              children: [
                Icon(icon, size: 18, color: p.accent),
                const SizedBox(width: Space.sm),
                Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.w600))),
                if (count != null && count! > 0) Pill('$count'),
                if (onMore != null)
                  IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.arrow_forward_rounded, size: 18), onPressed: onMore),
              ],
            ),
          ),
          child,
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(Space.md, Space.xs, Space.md, Space.md),
    child: Text(text, style: TextStyle(color: context.palette.textFaint)),
  );
}

class _AsyncList<T> extends StatelessWidget {
  const _AsyncList({required this.value, required this.empty, required this.item, this.max = 5});

  final AsyncValue<List<T>> value;
  final String empty;
  final Widget Function(T) item;
  final int max;

  @override
  Widget build(BuildContext context) => switch (value) {
    AsyncData(:final value) when value.isEmpty => _Empty(empty),
    AsyncData(:final value) => Column(children: [for (final v in value.take(max)) item(v), const SizedBox(height: Space.xs)]),
    AsyncError(:final error) => _Empty('Could not load: $error'),
    _ => const Padding(padding: EdgeInsets.all(Space.md), child: LinearProgressIndicator(minHeight: 2)),
  };
}

class _PullRow extends StatelessWidget {
  const _PullRow(this.pr);

  final PullRequest pr;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return ListTile(
      dense: true,
      leading: Avatar(url: pr.author.avatarUrl, name: pr.author.login, size: 26),
      title: Text(pr.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text('${pr.repo.fullName} #${pr.number} · ${timeAgo(pr.updatedAt)}', style: TextStyle(color: p.textMuted, fontSize: 12)),
      onTap: () => context.go(Routes.pull(pr.repo, pr.number)),
    );
  }
}

class _ReviewCard extends ConsumerWidget {
  const _ReviewCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = ref.watch(reviewRequestsProvider);
    return _Card(
      title: 'Needs your review',
      icon: Icons.rate_review_outlined,
      count: value.value?.length,
      onMore: () => context.go(Routes.pulls),
      child: _AsyncList(value: value, empty: 'No review requests. Nice.', item: (pr) => _PullRow(pr)),
    );
  }
}

class _MyPullsCard extends ConsumerWidget {
  const _MyPullsCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = ref.watch(myPullsProvider);
    return _Card(
      title: 'Your pull requests',
      icon: Icons.merge_type_rounded,
      count: value.value?.length,
      onMore: () => context.go(Routes.pulls),
      child: _AsyncList(value: value, empty: 'Nothing open.', item: (pr) => _PullRow(pr)),
    );
  }
}

class _CiCard extends ConsumerWidget {
  const _CiCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ws = ref.watch(workspaceProvider)!;
    final value = ref.watch(workspaceRunsProvider);
    final p = context.palette;
    final failing = value.value?.where((r) => r.status == RunStatus.failure).length ?? 0;
    return _Card(
      title: 'CI · ${ws.ref.name}',
      icon: Icons.play_circle_outline_rounded,
      count: failing,
      onMore: () => context.go(Routes.actions),
      child: _AsyncList(
        value: value,
        empty: 'No workflow runs yet.',
        item: (run) => ListTile(
          dense: true,
          leading: StatusDot(tone: runTone(run.status), pulse: run.status == RunStatus.running),
          title: Text(run.title.isEmpty ? run.name : run.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${run.name} · ${run.branch} · ${timeAgo(run.createdAt)}', style: TextStyle(color: p.textMuted, fontSize: 12)),
          trailing: run.status == RunStatus.failure
              ? TextButton(
                  onPressed: () => context.go('${Routes.run(ws.ref, run.id)}?diagnose=1'),
                  child: const Text('Diagnose'),
                )
              : null,
          onTap: () => context.go(Routes.run(ws.ref, run.id)),
        ),
      ),
    );
  }
}

class _ServersCard extends ConsumerWidget {
  const _ServersCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final servers = ref.watch(serversProvider);
    return _Card(
      title: 'Servers',
      icon: Icons.dns_outlined,
      count: servers.length,
      onMore: () => context.go(Routes.ops),
      child: servers.isEmpty
          ? Padding(
              padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.md),
              child: Row(
                children: [
                  Expanded(child: Text('Add a VPS to watch health, tail logs and run commands.', style: TextStyle(color: context.palette.textFaint))),
                  TextButton(onPressed: () => context.go(Routes.ops), child: const Text('Add')),
                ],
              ),
            )
          : Column(children: [for (final s in servers.take(4)) _ServerRow(server: s), const SizedBox(height: Space.xs)]),
    );
  }
}

class _ServerRow extends ConsumerWidget {
  const _ServerRow({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(telemetryProvider(server.id));
    final snap = t.snapshot;
    final p = context.palette;
    final tone = t.error != null
        ? Tone.danger
        : snap == null
        ? Tone.neutral
        : snap.healthy
        ? Tone.success
        : Tone.warning;
    return ListTile(
      dense: true,
      leading: StatusDot(tone: tone, pulse: snap == null && t.error == null),
      title: Text(server.name),
      subtitle: Text(
        t.error != null
            ? truncate(t.error!, 60)
            : snap == null
            ? 'Connecting…'
            : snap.alerts.isNotEmpty
            ? snap.alerts.first
            : 'CPU ${snap.cpuPercent.round()}% · Mem ${snap.memPercent.round()}% · Disk ${snap.diskPercent.round()}%',
        style: TextStyle(color: t.error != null ? p.danger : p.textMuted, fontSize: 12),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: t.cpu.length > 1 ? SizedBox(width: 72, child: Sparkline(values: t.cpu, height: 24, max: 100)) : null,
      onTap: () => context.go(Routes.server(server.id)),
    );
  }
}

class _SessionsCard extends ConsumerWidget {
  const _SessionsCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessions = ref.watch(agentSessionsProvider);
    return _Card(
      title: 'Recent agent sessions',
      icon: Icons.auto_awesome_rounded,
      count: sessions.length,
      onMore: () => context.go(Routes.agent),
      child: sessions.isEmpty
          ? const _Empty('Start one from the box above.')
          : Column(
              children: [
                for (final s in sessions.take(4)) SessionTile(session: s, onTap: () => context.go(Routes.agentSession(s.id))),
                const SizedBox(height: Space.xs),
              ],
            ),
    );
  }
}

class _InboxCard extends ConsumerWidget {
  const _InboxCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = ref.watch(inboxProvider);
    final p = context.palette;
    return _Card(
      title: 'Inbox',
      icon: Icons.notifications_none_rounded,
      count: value.value?.length,
      child: _AsyncList(
        value: value,
        empty: 'Inbox zero.',
        max: 6,
        item: (n) => ListTile(
          dense: true,
          leading: Icon(
            switch (n.type) {
              'PullRequest' => Icons.merge_type_rounded,
              'Issue' => Icons.adjust_rounded,
              'CheckSuite' => Icons.play_circle_outline_rounded,
              'Release' => Icons.sell_outlined,
              _ => Icons.notifications_none_rounded,
            },
            size: 18,
            color: p.textMuted,
          ),
          title: Text(n.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${n.repo.fullName} · ${n.reason.replaceAll('_', ' ')}', style: TextStyle(color: p.textMuted, fontSize: 12)),
          onTap: () {
            final number = n.number;
            if (number == null) return;
            context.go(n.type == 'PullRequest' ? Routes.pull(n.repo, number) : Routes.issue(n.repo, number));
          },
        ),
      ),
    );
  }
}
