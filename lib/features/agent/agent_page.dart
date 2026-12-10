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

/// Agent home: start a task, browse past sessions.
class AgentHubPage extends ConsumerStatefulWidget {
  const AgentHubPage({super.key});

  @override
  ConsumerState<AgentHubPage> createState() => _AgentHubPageState();
}

class _AgentHubPageState extends ConsumerState<AgentHubPage> {
  AgentMode _mode = AgentMode.build;

  void _start(String prompt) {
    if (ref.read(llmProvider) == null) {
      showToast(context, 'Add an AI provider in Settings first.', tone: Tone.warning);
      context.push(Routes.settings);
      return;
    }
    final id = startAgent(ref, mode: _mode, prompt: prompt);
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
          'Check the health of all my servers',
          'Why is ${servers.first.name} slow?',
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
              Panel(
                padding: const EdgeInsets.all(Space.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('What should Slash do?', style: context.text.titleLarge),
                    const SizedBox(height: 4),
                    Text(_mode.blurb, style: TextStyle(color: p.textMuted)),
                    const SizedBox(height: Space.md),
                    ModePicker(value: _mode, onChanged: (m) => setState(() => _mode = m)),
                    const SizedBox(height: Space.md),
                    Composer(
                      hint: switch (_mode) {
                        AgentMode.build => 'Describe a change, a bug or a feature…',
                        AgentMode.ask => 'Ask about the code, CI or history…',
                        AgentMode.ops => 'Describe a symptom or a task on your servers…',
                      },
                      onSubmit: _start,
                      onCommand: (text) => runInput(context, ref, text),
                    ),
                    const SizedBox(height: Space.md),
                    Wrap(
                      spacing: Space.sm,
                      runSpacing: Space.sm,
                      children: [
                        for (final s in _suggestions())
                          ActionChip(
                            label: Text(s),
                            avatar: Icon(Icons.north_east_rounded, size: 14, color: p.textMuted),
                            onPressed: s.startsWith('Pick') || s.startsWith('Add a server') ? null : () => _start(s),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              SectionHeader('Sessions', trailing: Text('${sessions.length}', style: TextStyle(color: p.textFaint))),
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
                for (final (i, s) in sessions.indexed)
                  SessionTile(session: s, onTap: () => context.go(Routes.agentSession(s.id)))
                      .animate()
                      .fadeIn(duration: 220.ms, delay: (20 * i.clamp(0, 10)).ms)
                      .slideY(begin: 0.04, end: 0),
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
      subtitle: [session.mode.label, if (session.repo != null) '${session.repo}@${session.branch}'].join(' · '),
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
      padding: const EdgeInsets.only(top: Space.md, bottom: Space.xs),
      child: Row(
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: p.accentSoft, borderRadius: const BorderRadius.all(Radii.sm)),
            child: Text('/', style: TextStyle(color: p.accent, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(width: Space.sm),
          Text('Slash', style: TextStyle(fontWeight: FontWeight.w600, color: p.textMuted)),
        ],
      ),
    );

    for (final m in session.history) {
      if (m.role == Role.user) {
        if (m.text.isEmpty) continue; // tool results only
        out.add(_UserBubble(text: m.text));
        lastWasAssistant = false;
        continue;
      }
      if (!lastWasAssistant) out.add(header());
      lastWasAssistant = true;
      for (final b in m.blocks) {
        switch (b) {
          case OpaqueBlock(:final raw) when raw['type'] == 'thinking' && '${raw['thinking'] ?? ''}'.trim().isNotEmpty:
            out.add(ThinkingIndicator(text: '${raw['thinking']}', active: false));
          case TextBlock(:final text) when text.trim().isNotEmpty:
            out.add(Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: MarkdownView(text)));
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
            out.add(ToolCallTile(activity: activity));
          default:
            break;
        }
      }
    }

    if (run.running) {
      if (!lastWasAssistant) out.add(header());
      // Tools from the in-flight turn that aren't in history yet.
      final known = {for (final m in session.history) ...m.toolUses.map((t) => t.id)};
      final live = run.tools.values.where((t) => !known.contains(t.id));
      if (run.text.isEmpty && live.isEmpty) out.add(ThinkingIndicator(text: run.thinking));
      if (run.thinking.isNotEmpty && run.text.isNotEmpty) out.add(ThinkingIndicator(text: run.thinking, active: false));
      if (run.text.isNotEmpty) out.add(Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: MarkdownView(run.text)));
      for (final t in live) {
        out.add(ToolCallTile(activity: t));
      }
    }
    return out;
  }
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
        padding: const EdgeInsets.only(top: Space.md, left: Space.xxl),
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

class _StagedBanner extends StatelessWidget {
  const _StagedBanner({required this.count, required this.running});

  final int count;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      constraints: const BoxConstraints(maxWidth: 860),
      margin: const EdgeInsets.symmetric(horizontal: Space.md),
      padding: const EdgeInsets.fromLTRB(Space.md, Space.xs, Space.xs, Space.xs),
      decoration: BoxDecoration(
        color: p.accentSoft,
        borderRadius: const BorderRadius.all(Radii.md),
        border: Border.all(color: p.accent.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.layers_rounded, size: 18, color: p.accent),
          const SizedBox(width: Space.sm),
          Expanded(child: Text('$count file${count == 1 ? '' : 's'} staged${running ? ' · still working' : ''}')),
          TextButton(
            onPressed: () => context.push(Routes.changes),
            child: const Text('Review & ship'),
          ),
        ],
      ),
    );
  }
}
