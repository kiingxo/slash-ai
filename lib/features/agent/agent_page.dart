import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../ai/agent/tool.dart';
import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../app/routes.dart';
import '../../commands/palette.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../ops/ops_state.dart';
import '../changes/changes_state.dart';
import '../shell/page_scaffold.dart';
import 'agent_state.dart';
import 'agent_widgets.dart';
import 'env_picker.dart';

/// Agent home: start a task, browse past sessions.
class AgentHubPage extends ConsumerStatefulWidget {
  const AgentHubPage({super.key});

  @override
  ConsumerState<AgentHubPage> createState() => _AgentHubPageState();
}

class _AgentHubPageState extends ConsumerState<AgentHubPage> {
  String? _target;

  String? _defaultTarget() {
    final servers = ref.read(serversProvider);
    if (_mode == AgentMode.ops || ref.read(workspaceProvider) == null) {
      return servers.isEmpty ? null : serverTarget(servers.first.id);
    }
    return workspaceTarget;
  }

  late AgentMode _mode = ref.read(serversProvider).isNotEmpty ? AgentMode.ops : AgentMode.build;

  void _start(String prompt) {
    if (ref.read(llmProvider) == null) {
      showToast(context, 'Add an AI provider in Settings first.', tone: Tone.warning);
      context.push(Routes.settings);
      return;
    }
    final id = startAgent(ref, mode: _mode, prompt: prompt, target: _target ?? _defaultTarget());
    context.go(Routes.agentSession(id));
  }

  List<String> _suggestions() {
    final ws = ref.watch(workspaceProvider);
    final servers = ref.watch(serversProvider);
    return switch (_mode) {
      AgentMode.build => [
        if (ws != null) ...[
          'Add tests for the least-tested module',
          'Find and fix a bug in error handling',
          'Improve the README with setup steps',
        ] else
          'Pick a repository first, then describe a change',
      ],
      AgentMode.ask => [
        if (ws != null) ...[
          'Explain the architecture of ${ws.ref.name}',
          'Why is CI failing?',
          'What changed in the last week?',
        ],
      ],
      AgentMode.ops => [
        if (servers.isNotEmpty) ...[
          'Check the health of all my servers and fix what’s wrong',
          'Why is ${servers.first.name} slow right now?',
          'Audit ${servers.first.name}: open ports, SSH config, updates, failed units',
          'Map ${servers.first.name}: what runs there, where configs and logs live',
          'Free up disk space safely on ${servers.first.name}',
        ] else
          'Add a server in Servers to use Ops mode',
      ],
    };
  }

  @override
  Widget build(BuildContext context) {
    final sessions = ref.watch(agentSessionsProvider);
    final p = context.palette;
    final ai = ref.watch(aiSettingsProvider).value;

    return PageScaffold(
      title: 'Agent',
      subtitle: ai?.isReady ?? false ? '${ai!.active.info.name} · ${ai.active.model}' : 'No model configured',
      actions: [
        if (sessions.isNotEmpty)
          IconButton(
            tooltip: 'Clear history',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () async {
              final ok = await confirm(context, title: 'Clear all sessions?', message: 'This deletes every agent conversation on this device.', destructive: true, confirmLabel: 'Clear');
              if (ok) ref.read(agentSessionsProvider.notifier).clearAll();
            },
          ),
      ],
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.xxl),
            children: [
              const SectionHeader('agent', accent: true, padding: EdgeInsets.only(top: Space.sm, bottom: Space.sm)),
              Text('What should Slash do?', style: context.text.headlineMedium),
              const SizedBox(height: 6),
              Text(_mode.blurb, style: TextStyle(color: p.textMuted, height: 1.45)),
              const SizedBox(height: Space.lg),
              EnvPicker(value: _target ?? _defaultTarget(), onChanged: (t) => setState(() => _target = t)),
              const SizedBox(height: Space.md),
              Composer(
                header: ModePicker(value: _mode, onChanged: (m) => setState(() => _mode = m)),
                hint: switch (_mode) {
                  AgentMode.build => 'Describe a change or a bug…',
                  AgentMode.ask => 'Ask about code, CI, history…',
                  AgentMode.ops => 'Describe a server symptom…',
                },
                onSubmit: _start,
                onCommand: (text) => runInput(context, ref, text),
              ),
              const SizedBox(height: Space.sm),
              if (ref.watch(serversProvider).isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => context.go(Routes.delegate(server: _serverOf(_target ?? _defaultTarget() ?? ''))),
                    icon: const Icon(Icons.smart_toy_outlined, size: 18),
                    label: const Text('Or hand it to Claude Code, Codex or Gemini on the server →'),
                  ),
                ),
              const SizedBox(height: Space.sm),
              for (final s in _suggestions())
                _Suggestion(
                  text: s,
                  onTap: s.startsWith('Pick') || s.startsWith('Add a server') ? null : () => _start(s),
                ),
              SectionHeader('sessions', padding: const EdgeInsets.fromLTRB(2, Space.xl, 2, Space.sm), trailing: Text('${sessions.length}', style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
              if (sessions.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: Space.xl),
                  child: EmptyState(
                    icon: Icons.auto_awesome_rounded,
                    title: 'No sessions yet',
                    message: 'Agents read your code, CI and servers, stage changes for review, and ask before touching anything live.',
                  ),
                )
              else
                DecoratedBox(
                  decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
                  child: ClipRRect(
                    borderRadius: const BorderRadius.all(Radii.lg),
                    child: Column(
                      children: [
                        for (final (i, s) in sessions.indexed) ...[
                          if (i > 0) Divider(height: 1, color: p.border),
                          SessionTile(session: s, onTap: () => context.go(Routes.agentSession(s.id)))
                              .animate()
                              .fadeIn(duration: 220.ms, delay: (20 * i.clamp(0, 10)).ms),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A conversation with the agent.
class AgentChatPage extends ConsumerStatefulWidget {
  const AgentChatPage({super.key, required this.sessionId});

  final String sessionId;

  @override
  ConsumerState<AgentChatPage> createState() => _AgentChatPageState();
}

class _AgentChatPageState extends ConsumerState<AgentChatPage> {
  final _scroll = ScrollController();
  bool _stick = true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (!_scroll.hasClients) return;
      _stick = _scroll.position.pixels >= _scroll.position.maxScrollExtent - 80;
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _follow() {
    if (!_stick) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  String _transcript(AgentSession s) => [
    for (final m in s.history)
      if (m.text.isNotEmpty) '${m.role == Role.user ? '## You' : '## Slash'}\n\n${m.text}',
  ].join('\n\n');

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(agentSessionsProvider.select((list) => list.where((s) => s.id == widget.sessionId).firstOrNull));
    if (session == null) {
      return PageScaffold(
        title: 'Session',
        showBack: true,
        body: EmptyState(
          icon: Icons.search_off_rounded,
          title: 'Session not found',
          action: FilledButton(onPressed: () => context.go(Routes.agent), child: const Text('All sessions')),
        ),
      );
    }

    final run = ref.watch(agentProvider(widget.sessionId));
    final controller = ref.read(agentProvider(widget.sessionId).notifier);
    final staged = ref.watch(stagedCountProvider);
    final p = context.palette;
    ref.listen(agentProvider(widget.sessionId), (_, _) => _follow());
    ref.listen(agentSessionsProvider, (_, _) => _follow());

    final turns = _buildTurns(session, run);

    return PageScaffold(
      title: session.title,
      subtitle: [session.mode.label, _whereOf(ref, session)].join(' · '),
      showBack: true,
      actions: [
        PopupMenuButton<String>(
          tooltip: 'Session',
          onSelected: (v) async {
            switch (v) {
              case 'copy':
                await copyToClipboard(context, _transcript(session), label: 'Transcript copied');
              case 'delete':
                controller.stop();
                ref.read(agentSessionsProvider.notifier).remove(session.id);
                if (context.mounted) context.go(Routes.agent);
              default:
                final mode = AgentMode.values.byName(v);
                controller.setMode(mode);
            }
          },
          itemBuilder: (_) => [
            for (final m in AgentMode.values)
              if (m != session.mode)
                PopupMenuItem(
                  value: m.name,
                  enabled: !run.running,
                  child: ListTile(leading: Icon(modeIcon(m)), title: Text('Switch to ${m.label}')),
                ),
            const PopupMenuItem(value: 'copy', child: ListTile(leading: Icon(Icons.copy_rounded), title: Text('Copy transcript'))),
            const PopupMenuItem(value: 'delete', child: ListTile(leading: Icon(Icons.delete_outline_rounded), title: Text('Delete session'))),
          ],
        ),
      ],
      body: Column(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 860),
                child: session.history.isEmpty && !run.running
                    ? _EmptyChat(mode: session.mode)
                    : ListView(
                        controller: _scroll,
                        padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.xl),
                        children: [
                          ...turns,
                          if (run.approval != null)
                            Padding(
                              padding: const EdgeInsets.only(top: Space.sm),
                              child: ApprovalCard(approval: run.approval!, onAnswer: controller.answerApproval)
                                  .animate()
                                  .fadeIn(duration: 200.ms)
                                  .shake(hz: 2, offset: const Offset(2, 0), duration: 300.ms),
                            ),
                          if (run.error != null)
                            Padding(
                              padding: const EdgeInsets.only(top: Space.md),
                              child: Panel(
                                borderColor: p.danger.withValues(alpha: 0.5),
                                color: p.danger.withValues(alpha: 0.06),
                                child: Row(
                                  children: [
                                    Icon(Icons.error_outline_rounded, color: p.danger, size: 18),
                                    const SizedBox(width: Space.sm),
                                    Expanded(child: Text(run.error!)),
                                  ],
                                ),
                              ),
                            ),
                          if (!run.running && session.usage.output > 0)
                            Padding(
                              padding: const EdgeInsets.only(top: Space.lg),
                              child: Text(
                                '${compactNumber(session.usage.input)} in · ${compactNumber(session.usage.output)} out tokens',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: p.textFaint, fontSize: 11.5),
                              ),
                            ),
                        ],
                      ),
              ),
            ),
          ),
          if (staged > 0 && session.mode == AgentMode.build)
            _StagedBanner(count: staged, running: run.running),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Space.md, Space.xs, Space.md, Space.md),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 860),
                child: Composer(
                  running: run.running,
                  hint: run.running ? 'Working…' : 'Reply, or give the next instruction…',
                  onSubmit: (text) {
                    _stick = true;
                    unawaited(controller.send(text));
                  },
                  onCommand: (text) => runInput(context, ref, text),
                  onStop: controller.stop,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildTurns(AgentSession session, AgentRun run) {
    final p = context.palette;
    final out = <Widget>[];
    var lastWasAssistant = false;
    final results = {
      for (final m in session.history)
        for (final b in m.blocks.whereType<ToolResultBlock>()) b.toolUseId: b,
    };

    Widget header() => Padding(
      padding: const EdgeInsets.only(top: Space.lg, bottom: Space.xs),
      child: Row(
        children: [
          const SlashMark(size: 20),
          const SizedBox(width: Space.sm),
          Text('SLASH', style: SlashTheme.label(p, color: p.textMuted)),
        ],
      ),
    );

    // Consecutive tool calls render as one ruled group.
    final pending = <Widget>[];
    void flush() {
      if (pending.isEmpty) return;
      out.add(ToolGroup(children: List.of(pending)));
      pending.clear();
    }

    void add(Widget w) {
      flush();
      out.add(w);
    }

    for (final m in session.history) {
      if (m.role == Role.user) {
        if (m.text.isEmpty) continue; // tool results only
        add(_UserBubble(text: m.text));
        lastWasAssistant = false;
        continue;
      }
      if (!lastWasAssistant) add(header());
      lastWasAssistant = true;
      for (final b in m.blocks) {
        switch (b) {
          case OpaqueBlock(:final raw) when raw['type'] == 'thinking' && '${raw['thinking'] ?? ''}'.trim().isNotEmpty:
            add(ThinkingIndicator(text: '${raw['thinking']}', active: false));
          case TextBlock(:final text) when text.trim().isNotEmpty:
            add(Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: MarkdownView(text)));
          case ToolUseBlock(:final id, :final name):
            final result = results[id];
            final activity = run.tools[id] ??
                ToolActivity(
                  id: id,
                  name: name,
                  label: name.replaceAll('_', ' '),
                  risk: ToolRisk.read,
                  output: result?.content ?? '',
                  isError: result?.isError ?? false,
                );
            pending.add(ToolCallTile(activity: activity));
          default:
            break;
        }
      }
    }

    if (run.running) {
      if (!lastWasAssistant) add(header());
      // Tools from the in-flight turn that aren't in history yet.
      final known = {for (final m in session.history) ...m.toolUses.map((t) => t.id)};
      final live = run.tools.values.where((t) => !known.contains(t.id));
      if (run.text.isEmpty && live.isEmpty) add(ThinkingIndicator(text: run.thinking));
      if (run.thinking.isNotEmpty && run.text.isNotEmpty) add(ThinkingIndicator(text: run.thinking, active: false));
      if (run.text.isNotEmpty) add(Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: MarkdownView(run.text)));
      for (final t in live) {
        pending.add(ToolCallTile(activity: t));
      }
    }
    flush();
    return out;
  }
}

String _whereOf(WidgetRef ref, AgentSession session) {
  final t = session.target;
  if (t != null && t.startsWith('server:')) {
    final sv = ref.read(serversProvider).where((s) => 'server:${s.id}' == t).firstOrNull;
    if (sv != null) return 'on ${sv.name}';
  }
  if (t == workspaceTarget && session.repo != null) return '${session.repo}@${session.branch} · phone';
  return session.repo == null ? 'no target' : '${session.repo}@${session.branch}';
}

class _UserBubble extends StatelessWidget {
  const _UserBubble({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.only(top: Space.lg, left: 56),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: p.raised,
            border: Border.all(color: p.border),
            borderRadius: const BorderRadius.only(topLeft: Radii.lg, topRight: Radii.lg, bottomLeft: Radii.lg, bottomRight: Radius.circular(4)),
          ),
          child: SelectableText(text, style: const TextStyle(height: 1.45)),
        ),
      ),
    ).animate().fadeIn(duration: 160.ms).slideX(begin: 0.03, end: 0);
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat({required this.mode});

  final AgentMode mode;

  @override
  Widget build(BuildContext context) {
    return EmptyState(
      icon: modeIcon(mode),
      title: '${mode.label} mode',
      message: '${mode.blurb}\n\nType / for commands.',
    );
  }
}

class _StagedBanner extends ConsumerWidget {
  const _StagedBanner({required this.count, required this.running});

  final int count;
  final bool running;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    ref.watch(changesProvider);
    final cs = ref.read(changesetProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.md, 0),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
        child: Material(
          color: p.surface,
          shape: RoundedRectangleBorder(borderRadius: const BorderRadius.all(Radii.md), side: BorderSide(color: p.border)),
          child: InkWell(
            borderRadius: const BorderRadius.all(Radii.md),
            onTap: () => context.push(Routes.changes),
            child: SizedBox(
              height: kTouch,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    Text('▤ $count', style: SlashTheme.mono(size: 12, color: p.accent, height: 1.2)),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text.rich(
                        TextSpan(children: [
                          TextSpan(text: 'file${count == 1 ? '' : 's'} staged${running ? ' · working' : ''} · '),
                          TextSpan(text: '+${cs.additions} ', style: SlashTheme.mono(size: 12, color: p.success)),
                          TextSpan(text: '−${cs.deletions}', style: SlashTheme.mono(size: 12, color: p.danger)),
                        ]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text('ship →', style: SlashTheme.mono(size: 12, color: p.accent, height: 1.2)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String? _serverOf(String target) => target.startsWith('server:') ? target.substring(7) : null;

class _Suggestion extends StatelessWidget {
  const _Suggestion({required this.text, this.onTap});

  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return InkWell(
      onTap: onTap,
      borderRadius: const BorderRadius.all(Radii.sm),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kTouch),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 10),
          child: Row(
            children: [
              Text('↳', style: SlashTheme.mono(size: 13, color: onTap == null ? p.textFaint : p.accent, height: 1.2)),
              const SizedBox(width: 10),
              Expanded(child: Text(text, style: TextStyle(color: onTap == null ? p.textFaint : p.textMuted))),
            ],
          ),
        ),
      ),
    );
  }
}
