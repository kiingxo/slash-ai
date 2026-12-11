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
import '../../env/command_policy.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/alerts/alerts_state.dart';
import '../../ops/audit.dart';
import '../agent/agent_state.dart';
import '../agent/incident_card.dart';
import '../agent/agent_widgets.dart';
import '../ops/ops_widgets.dart';
import '../ops/ops_page.dart';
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

const _weekdays = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];
const _months = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];

String _dateLabel(DateTime d) => '${_weekdays[d.weekday - 1]} ${d.day} ${_months[d.month - 1]}';

/// "Today": what needs you across code, CI and servers, then everything else.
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
    final p = context.palette;

    final reviews = ref.watch(reviewRequestsProvider).value ?? const <PullRequest>[];
    final runs = ref.watch(workspaceRunsProvider).value ?? const <WorkflowRun>[];
    final failing = _latestFailures(runs);
    final servers = ref.watch(serversProvider);
    final incidents = ref.watch(activeIncidentsProvider).where((i) => i.active).toList()
      ..sort((a, b) => b.severity.index.compareTo(a.severity.index));
    final needs = incidents.length + failing.length + reviews.length;
    final needsAi = !(ai?.isReady ?? false);
    final needsGitHub = session == null;
    final needsServer = servers.isEmpty;
    final setup = needsAi || (needsServer && needsGitHub);

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          color: p.accent,
          backgroundColor: p.surface,
          onRefresh: () => _refresh(ref),
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(18, Space.md, 18, Space.xxl),
                children: [
                  Row(
                    children: [
                      const SlashMark(size: 30),
                      const SizedBox(width: 10),
                      Expanded(child: session == null ? const SizedBox.shrink() : const Align(alignment: Alignment.centerLeft, child: WorkspaceChip())),
                      _InfoButton(
                        badge: setup,
                        onTap: () => showOpsSheet<void>(
                          context,
                          title: 'Getting set up',
                          builder: (_) => _SetupCard(needsAi: needsAi, needsServer: needsServer, needsGitHub: needsGitHub),
                        ),
                      ),
                      _AccountButton(user: session?.user),
                    ],
                  ),
                  const SizedBox(height: Space.lg),
                  _Ticker(reviews: reviews.length, failing: failing.length, servers: servers, github: session != null),
                  const SizedBox(height: 20),
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: '/ pulse · ', style: TextStyle(color: p.accent)),
                      TextSpan(text: _dateLabel(DateTime.now()).toUpperCase(), style: TextStyle(color: p.accent)),
                    ]),
                    style: SlashTheme.label(p),
                  ),
                  const SizedBox(height: Space.sm),
                  Text(
                    needs > 0
                        ? '${needs == 1 ? 'One thing needs' : '${_word(needs)} things need'} you.'
                        : servers.isEmpty
                        ? 'Nothing watched yet.'
                        : 'Nothing needs you.',
                    style: context.text.headlineMedium?.copyWith(fontSize: 24, height: 1.15),
                  ),
                  const SizedBox(height: Space.md),
                  if (incidents.isNotEmpty) ...[
                    SectionHeader(
                      incidents.length == 1 ? 'incident' : '${incidents.length} incidents',
                      accent: true,
                      padding: const EdgeInsets.fromLTRB(2, 4, 0, 10),
                      trailing: SectionLink('alerts', onTap: () => context.go(Routes.alerts)),
                    ),
                    for (final i in incidents.take(3)) IncidentCard(incident: i),
                    const SizedBox(height: Space.md),
                  ],
                  _FleetStrip(servers: servers),
                  const _Activity(),
                  const SizedBox(height: 22),
                  const _AskBar(),
                  if (failing.isNotEmpty || reviews.isNotEmpty) ...[
                    const SectionHeader('needs you', padding: EdgeInsets.fromLTRB(2, 22, 2, 10)),
                    for (final run in failing.take(2))
                      _AttentionCard(
                        leading: const _Dot(tone: Tone.danger),
                        title: run.name,
                        meta: 'failed · ${run.branch} · #${run.runNumber} · ${timeAgo(run.createdAt)}',
                        primary: ('Diagnose', () => context.go('${Routes.run(ws!.ref, run.id)}?diagnose=1')),
                        secondary: ('Logs', () => context.go(Routes.run(ws!.ref, run.id))),
                        outlinedPrimary: false,
                      ),
                    for (final pr in reviews.take(3))
                      _AttentionCard(
                        leading: Avatar(url: pr.author.avatarUrl, name: pr.author.login, size: 26),
                        title: pr.title,
                        meta: '#${pr.number} · ${pr.repo.name} · ${timeAgo(pr.updatedAt)}',
                        diff: (pr.additions, pr.deletions),
                        primary: ('Review with AI', () => context.go('${Routes.pull(pr.repo, pr.number)}?review=1')),
                        secondary: ('Open', () => context.go(Routes.pull(pr.repo, pr.number))),
                        outlinedPrimary: true,
                      ),
                  ],
                  if (session != null) const _JumpRow(),
                  const _SessionsSection(),
                  if (session != null) const _InboxSection(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static List<WorkflowRun> _latestFailures(List<WorkflowRun> runs) {
    final seen = <String>{};
    final out = <WorkflowRun>[];
    for (final r in runs) {
      if (!seen.add(r.name)) continue;
      if (r.status == RunStatus.failure) out.add(r);
    }
    return out;
  }

  static String _word(int n) => switch (n) {
    2 => 'Two',
    3 => 'Three',
    4 => 'Four',
    5 => 'Five',
    _ => '$n',
  };
}

class _InfoButton extends StatelessWidget {
  const _InfoButton({required this.badge, required this.onTap});

  /// Marks unfinished setup.
  final bool badge;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Tooltip(
      message: 'About Today and setup',
      child: InkResponse(
        onTap: onTap,
        radius: 24,
        child: SizedBox.square(
          dimension: kTouch,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(Icons.info_outline_rounded, color: p.textMuted),
              if (badge)
                Positioned(
                  top: 11,
                  right: 10,
                  child: Container(width: 8, height: 8, decoration: BoxDecoration(color: p.accent, shape: BoxShape.circle)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AccountButton extends StatelessWidget {
  const _AccountButton({this.user});

  final GhUser? user;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Settings',
      child: InkResponse(
        onTap: () => context.push(Routes.settings),
        radius: 24,
        child: SizedBox.square(
          dimension: kTouch,
          child: Center(
            child: user == null
                ? Icon(Icons.tune_rounded, color: context.palette.textMuted)
                : Avatar(url: user!.avatarUrl, name: user!.login, size: 34),
          ),
        ),
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot({required this.tone});

  final Tone tone;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 6, left: 2, right: 2),
    child: Container(width: 8, height: 8, decoration: BoxDecoration(shape: BoxShape.circle, color: tone.color(context.palette))),
  );
}

/// One-line mono status strip under the header.
class _Ticker extends ConsumerWidget {
  const _Ticker({required this.reviews, required this.failing, required this.servers, required this.github});

  final bool github;
  final int reviews;
  final int failing;
  final List<ServerProfile> servers;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    var up = 0;
    for (final s in servers.take(6)) {
      final t = ref.watch(telemetryProvider(s.id));
      if (t.snapshot != null && t.error == null) up++;
    }
    TextSpan item(Color c, String text) => TextSpan(children: [
      TextSpan(text: '● ', style: TextStyle(color: c)),
      TextSpan(text: text),
      const TextSpan(text: '    '),
    ]);
    return Text.rich(
      TextSpan(children: [
        if (github) ...[
          item(reviews > 0 ? p.accent : p.textFaint, '$reviews review${reviews == 1 ? '' : 's'}'),
          item(failing > 0 ? p.danger : p.success, failing > 0 ? '$failing failing' : 'ci green'),
        ],
        if (servers.isNotEmpty) item(up == servers.take(6).length ? p.success : p.warning, '$up/${servers.take(6).length} up'),
      ]),
      maxLines: 1,
      overflow: TextOverflow.fade,
      softWrap: false,
      style: SlashTheme.mono(size: 11.5, color: p.textMuted, height: 1.2),
    );
  }
}

class _SetupCard extends StatelessWidget {
  const _SetupCard({required this.needsAi, required this.needsServer, required this.needsGitHub});

  final bool needsAi;
  final bool needsServer;
  final bool needsGitHub;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget step(int n, String title, String body, bool todo) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('0$n', style: SlashTheme.mono(size: 12, color: todo ? p.accent : p.textFaint, height: 1.4)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontWeight: FontWeight.w600, color: todo ? p.text : p.textFaint, decoration: todo ? null : TextDecoration.lineThrough)),
                const SizedBox(height: 2),
                Text(body, style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.4)),
              ],
            ),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Today shows only what needs you: incidents, your servers, and agent sessions. '
            'Everything else stays a tap away behind the / button.',
            style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.45),
          ),
          const SizedBox(height: Space.lg),
          Text('SETUP', style: SlashTheme.label(p, size: 10.5, color: p.textFaint)),
          const SizedBox(height: Space.sm),
          step(1, 'Connect a model', 'Claude, GPT, Gemini, OpenRouter or a local model. Your key, on this phone.', needsAi),
          step(2, 'Add a server', 'SSH in once. Slash watches it, alerts you, and its agent can work inside it.', needsServer),
          step(3, 'Link GitHub (optional)', 'Code, CI and deploys joined to what happens on your servers.', needsGitHub),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    context.push(Routes.settings);
                  },
                  child: Text(needsAi ? 'Connect model' : 'Settings'),
                ),
              ),
              const SizedBox(width: Space.sm),
              Expanded(
                child: OutlinedButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    context.go(Routes.ops);
                  },
                  child: Text(needsServer ? 'Add server' : 'Fleet'),
                ),
              ),
            ],
          ),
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
  late AgentMode _mode = AgentMode.ops;

  @override
  Widget build(BuildContext context) {
    return Composer(
      header: ModePicker(value: _mode, onChanged: (m) => setState(() => _mode = m)),
      hint: switch (_mode) {
        AgentMode.build => 'Describe a change or a bug…',
        AgentMode.ask => 'Ask about code, CI, history…',
        AgentMode.ops => 'Describe a server symptom…',
      },
      onSubmit: (text) {
        if (ref.read(llmProvider) == null) {
          showToast(context, 'Add an AI provider in Settings first.', tone: Tone.warning);
          return;
        }
        final id = startAgent(ref, mode: _mode, prompt: text);
        context.go(Routes.agentSession(id));
      },
      onCommand: (text) => runInput(context, ref, text),
    );
  }
}

/// A thing that needs a decision, with its two likely actions.
class _AttentionCard extends StatelessWidget {
  const _AttentionCard({
    required this.leading,
    required this.title,
    required this.meta,
    required this.primary,
    required this.secondary,
    required this.outlinedPrimary,
    this.diff,
  });

  final Widget leading;
  final String title;
  final String meta;
  final (int, int)? diff;
  final (String, VoidCallback) primary;
  final (String, VoidCallback) secondary;
  final bool outlinedPrimary;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.surface,
          border: Border.all(color: p.border),
          borderRadius: const BorderRadius.all(Radii.lg),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                leading,
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500)),
                      const SizedBox(height: 3),
                      Text.rich(
                        TextSpan(children: [
                          TextSpan(text: meta),
                          if (diff != null) ...[
                            TextSpan(text: '  +${diff!.$1}', style: TextStyle(color: p.success)),
                            TextSpan(text: ' −${diff!.$2}', style: TextStyle(color: p.danger)),
                          ],
                        ]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SlashTheme.mono(size: 11.5, color: p.textFaint, height: 1.3),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: outlinedPrimary
                      ? OutlinedButton(
                          style: OutlinedButton.styleFrom(foregroundColor: p.accent, side: BorderSide(color: p.accent)),
                          onPressed: primary.$2,
                          child: Text(primary.$1),
                        )
                      : FilledButton(onPressed: primary.$2, child: Text(primary.$1)),
                ),
                const SizedBox(width: Space.sm),
                OutlinedButton(onPressed: secondary.$2, child: Text(secondary.$1)),
              ],
            ),
          ],
        ),
      ),
    ).animate().fadeIn(duration: 240.ms).slideY(begin: 0.04, end: 0, curve: Motion.curve);
  }
}

class _FleetStrip extends StatelessWidget {
  const _FleetStrip({required this.servers});

  final List<ServerProfile> servers;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          'fleet',
          padding: const EdgeInsets.fromLTRB(2, 6, 0, 10),
          trailing: SectionLink(servers.isEmpty ? 'add' : 'all', onTap: () => context.go(Routes.ops)),
        ),
        if (servers.isEmpty)
          Text('Add a VPS to watch health, tail logs and open a terminal.', style: TextStyle(color: p.textFaint))
        else
          for (final (i, s) in servers.take(3).indexed) ...[
            if (i > 0) const SizedBox(height: Space.sm),
            ServerCard(server: s),
          ],
        if (servers.length > 3)
          Padding(
            padding: const EdgeInsets.only(top: Space.sm),
            child: Text('+${servers.length - 3} more in Fleet', style: SlashTheme.mono(size: 11, color: p.textFaint)),
          ),
      ],
    );
  }
}

/// The last few changes made on any server: what, where, when. Read-only
/// checks are left to the audit log, and repeats read once.
class _Activity extends ConsumerWidget {
  const _Activity();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final entries = <({AuditEntry e, int n})>[];
    for (final e in ref.watch(auditLogProvider)) {
      if (e.source != AuditSource.delegate && classifyCommand(e.command) == CommandClass.readOnly) continue;
      final last = entries.isEmpty ? null : entries.last;
      if (last != null && last.e.serverId == e.serverId && last.e.command == e.command) {
        entries[entries.length - 1] = (e: last.e, n: last.n + 1);
      } else if (entries.length == 4) {
        break;
      } else {
        entries.add((e: e, n: 1));
      }
    }
    if (entries.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          'activity',
          padding: const EdgeInsets.fromLTRB(2, 22, 0, 8),
          trailing: SectionLink('audit', onTap: () => context.go(Routes.audit())),
        ),
        for (final (:e, :n) in entries)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Text(
                  e.exitCode == null ? '·' : (e.failed ? '✕' : '✓'),
                  style: SlashTheme.mono(size: 11.5, color: e.failed ? p.danger : p.success),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: '${e.serverName}  ', style: TextStyle(color: p.textFaint)),
                        TextSpan(text: e.command.split('\n').first, style: TextStyle(color: p.text)),
                        if (n > 1) TextSpan(text: '  ×$n', style: TextStyle(color: p.textFaint)),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SlashTheme.mono(size: 11.5),
                  ),
                ),
                const SizedBox(width: 8),
                Text(timeAgo(e.at), style: SlashTheme.mono(size: 11, color: p.textFaint)),
              ],
            ),
          ),
      ],
    );
  }
}

/// Destinations that don't have a tab.
class _JumpRow extends StatelessWidget {
  const _JumpRow();

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final items = [
      (Icons.code_rounded, 'Code', Routes.code),
      (Icons.adjust_rounded, 'Issues', Routes.issues),
      (Icons.play_circle_outline_rounded, 'CI', Routes.actions),
      (Icons.insights_rounded, 'Insights', Routes.insights),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 22),
      child: Row(
        children: [
          for (final (i, (icon, label, route)) in items.indexed) ...[
            if (i > 0) const SizedBox(width: Space.sm),
            Expanded(
              child: Material(
                color: p.canvas,
                shape: RoundedRectangleBorder(borderRadius: const BorderRadius.all(Radii.md), side: BorderSide(color: p.border)),
                child: InkWell(
                  borderRadius: const BorderRadius.all(Radii.md),
                  onTap: () => context.go(route),
                  child: SizedBox(
                    height: 60,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(icon, size: 19, color: p.textMuted),
                        const SizedBox(height: 5),
                        Text(label.toUpperCase(), style: SlashTheme.label(p, size: 9.5, color: p.textMuted)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Section with a hairline-ruled list body.
class _RuledSection extends StatelessWidget {
  const _RuledSection({required this.title, required this.children, this.onMore});

  final String title;
  final List<Widget> children;
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          title,
          padding: const EdgeInsets.fromLTRB(2, 22, 0, 6),
          trailing: onMore == null ? null : SectionLink('all', onTap: onMore!),
        ),
        DecoratedBox(
          decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
          child: ClipRRect(
            borderRadius: const BorderRadius.all(Radii.lg),
            child: Column(
              children: [
                for (final (i, c) in children.indexed) ...[
                  if (i > 0) Divider(height: 1, color: p.border),
                  c,
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SessionsSection extends ConsumerWidget {
  const _SessionsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Sessions that never got a message (a send that failed, say) are noise here.
    final sessions = ref.watch(agentSessionsProvider).where((s) => s.history.isNotEmpty).toList();
    if (sessions.isEmpty) return const SizedBox.shrink();
    return _RuledSection(
      title: 'agent sessions',
      onMore: () => context.go(Routes.agent),
      children: [
        for (final s in sessions.take(3))
          SessionTile(session: s, compact: true, onTap: () => context.go(Routes.agentSession(s.id))),
      ],
    );
  }
}

class _InboxSection extends ConsumerWidget {
  const _InboxSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final items = ref.watch(inboxProvider).value ?? const <Notification>[];
    if (items.isEmpty) return const SizedBox.shrink();
    return _RuledSection(
      title: 'inbox',
      children: [
        for (final n in items.take(5))
          InkWell(
            onTap: () {
              final number = n.number;
              if (number == null) return;
              context.go(n.type == 'PullRequest' ? Routes.pull(n.repo, number) : Routes.issue(n.repo, number));
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: 12),
              child: Row(
                children: [
                  SizedBox(
                    width: 52,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Pill(switch (n.type) {
                        'PullRequest' => 'pr',
                        'Issue' => 'issue',
                        'CheckSuite' => 'ci',
                        'Release' => 'rel',
                        _ => 'note',
                      }),
                    ),
                  ),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(n.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        const SizedBox(height: 2),
                        Text('${n.repo.name} · ${n.reason.replaceAll('_', ' ')}', style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.2)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
