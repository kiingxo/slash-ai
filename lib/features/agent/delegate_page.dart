import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../ops/agents/cli_agents.dart';
import '../../ops/ops_state.dart';
import '../shell/page_scaffold.dart';
import 'agent_widgets.dart';
import 'delegate_state.dart';

/// Hand a task to Claude Code, Codex or Gemini CLI running on a server, and
/// watch it work from the phone.
class DelegatePage extends ConsumerStatefulWidget {
  const DelegatePage({super.key, this.runId, this.serverId, this.agent});

  final String? runId;
  final String? serverId;
  final String? agent;

  @override
  ConsumerState<DelegatePage> createState() => _DelegatePageState();
}

class _DelegatePageState extends ConsumerState<DelegatePage> {
  String? _server;
  CliAgent? _agent;
  CliAutonomy _autonomy = CliAutonomy.readOnly;
  bool _lendKey = false;
  final _cwd = TextEditingController(text: '~');

  @override
  void initState() {
    super.initState();
    final servers = ref.read(serversProvider);
    _server = widget.serverId ?? servers.firstOrNull?.id;
    _agent = CliAgent.values.where((a) => a.name == widget.agent).firstOrNull;
  }

  @override
  void dispose() {
    _cwd.dispose();
    super.dispose();
  }

  Future<void> _start(String prompt) async {
    final server = _server;
    final agent = _agent;
    if (server == null || agent == null || prompt.trim().isEmpty) return;
    if (_autonomy == CliAutonomy.full) {
      final ok = await confirm(
        context,
        title: 'Full access?',
        message: '${agent.label} will run any command on this server without asking. Use this only on machines you can rebuild.',
        confirmLabel: 'Run with full access',
        destructive: true,
      );
      if (!ok) return;
    }
    final id = await ref.read(delegateRunsProvider.notifier).start(
      serverId: server,
      agent: agent,
      autonomy: _autonomy,
      prompt: prompt.trim(),
      cwd: _cwd.text.trim().isEmpty ? '~' : _cwd.text.trim(),
      lendKey: _lendKey,
    );
    if (mounted) context.go(Routes.delegateRun(id));
  }

  @override
  Widget build(BuildContext context) {
    final runId = widget.runId;
    if (runId != null) return _RunView(runId: runId);
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final avail = _server == null ? null : ref.watch(cliAvailabilityProvider(_server!));
    final installed = avail?.value?.installed ?? const <CliAgent>{};
    final agent = _agent != null && installed.contains(_agent) ? _agent : installed.firstOrNull;
    if (agent != _agent && agent != null) WidgetsBinding.instance.addPostFrameCallback((_) => setState(() => _agent = agent));
    final keyAvailable = agent != null && (ref.watch(aiSettingsProvider).value?.configs[agent.providerId]?.apiKey ?? '').isNotEmpty;
    final history = ref.watch(delegateRunsProvider);
    final pad = context.isCompact ? Space.md : Space.lg;

    return PageScaffold(
      title: 'Delegate',
      subtitle: 'Claude Code, Codex or Gemini on your server',
      showBack: true,
      body: Column(
        children: [
          Expanded(
            child: ListView(
              padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.lg),
              children: [
                const SectionHeader('server', accent: true),
                if (servers.isEmpty)
                  Text('Add a server first.', style: TextStyle(color: p.textMuted))
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final s in servers)
                        ChoiceChip(
                          label: Text(s.name),
                          selected: s.id == _server,
                          onSelected: (_) => setState(() {
                            _server = s.id;
                            _agent = null;
                          }),
                        ),
                    ],
                  ),
                const SectionHeader('agent'),
                if (avail == null)
                  const SizedBox.shrink()
                else
                  avail.when(
                    loading: () => Row(
                      children: [
                        const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                        const SizedBox(width: 10),
                        Text('Looking for claude, codex, gemini…', style: SlashTheme.mono(size: 12, color: p.textMuted)),
                      ],
                    ),
                    error: (e, _) => Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
                    data: (a) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final c in CliAgent.values)
                          if (a.installed.contains(c))
                            _AgentRow(
                              agent: c,
                              version: a.versions[c],
                              installed: true,
                              selected: c == agent,
                              onTap: () => setState(() => _agent = c),
                            ),
                        if (a.installed.isEmpty)
                          Panel(
                            padding: const EdgeInsets.all(Space.md),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('No coding agent on this server yet'),
                                const SizedBox(height: 6),
                                SelectableText(
                                  'npm i -g @anthropic-ai/claude-code\nnpm i -g @openai/codex\nnpm i -g @google/gemini-cli',
                                  style: SlashTheme.mono(size: 11.5, color: p.textMuted, height: 1.5),
                                ),
                              ],
                            ),
                          )
                        else if (a.installed.length < CliAgent.values.length)
                          Text(
                            'not installed: ${CliAgent.values.where((c) => !a.installed.contains(c)).map((c) => c.binary).join(', ')}',
                            style: SlashTheme.mono(size: 11, color: p.textFaint),
                          ),
                      ],
                    ),
                  ),
                if (agent != null) ...[
                  const SectionHeader('autonomy'),
                  SegmentedButton<CliAutonomy>(
                    showSelectedIcon: false,
                    segments: [
                      for (final a in CliAutonomy.values)
                        ButtonSegment(
                          value: a,
                          label: Text(a.label, style: TextStyle(color: a == CliAutonomy.full ? p.danger : null)),
                        ),
                    ],
                    selected: {_autonomy},
                    onSelectionChanged: (v) => setState(() => _autonomy = v.first),
                  ),
                  const SizedBox(height: 6),
                  Text(_autonomy.blurb, style: TextStyle(color: p.textMuted, fontSize: 12.5)),
                  const SectionHeader('working directory'),
                  TextField(
                    controller: _cwd,
                    autocorrect: false,
                    style: SlashTheme.mono(size: 13, color: p.text),
                    decoration: const InputDecoration(hintText: '~/app or /srv/api', isDense: true),
                  ),
                  if (keyAvailable) ...[
                    const SizedBox(height: Space.sm),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _lendKey,
                      onChanged: (v) => setState(() => _lendKey = v),
                      title: Text('Lend my ${agent.providerId} key for this run'),
                      subtitle: Text(
                        'Only if ${agent.binary} isn\'t logged in on the server. Sent over SSH on stdin, never stored there.',
                        style: TextStyle(color: p.textMuted, fontSize: 12.5),
                      ),
                    ),
                  ],
                ],
                if (history.isNotEmpty) ...[
                  const SectionHeader('recent'),
                  DecoratedBox(
                    decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
                    child: Column(
                      children: [
                        for (final (i, r) in history.take(12).indexed) ...[
                          if (i > 0) Divider(height: 1, color: p.border),
                          ListTile(
                            dense: true,
                            onTap: () => context.go(Routes.delegateRun(r.id)),
                            leading: r.running ? const StatusDot(tone: Tone.accent, pulse: true) : Text('/', style: SlashTheme.mono(size: 14, color: p.textFaint)),
                            title: Text(r.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text('${r.agent.label} · ${r.serverName}${r.cost > 0 ? ' · \$${r.cost.toStringAsFixed(2)}' : ''}',
                                style: SlashTheme.mono(size: 11, color: p.textFaint)),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(pad, 0, pad, Space.sm),
              child: Composer(
                hint: agent == null ? 'Pick a server with an agent installed' : 'Task for ${agent.label}…',
                onSubmit: _start,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({required this.agent, required this.installed, required this.selected, this.version, this.onTap});

  final CliAgent agent;
  final bool installed;
  final bool selected;
  final String? version;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return InkWell(
      onTap: onTap,
      borderRadius: const BorderRadius.all(Radii.md),
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        decoration: BoxDecoration(
          color: selected ? p.accentSoft : p.surface,
          border: Border.all(color: selected ? p.accent : p.border),
          borderRadius: const BorderRadius.all(Radii.md),
        ),
        child: Row(
          children: [
            Text(agent.binary, style: SlashTheme.mono(size: 13, color: installed ? p.accent : p.textFaint)),
            const SizedBox(width: 10),
            Expanded(child: Text(agent.label, style: TextStyle(fontWeight: FontWeight.w600, color: installed ? p.text : p.textFaint))),
            Text(installed ? (version ?? 'installed') : 'not installed', style: SlashTheme.mono(size: 11, color: p.textFaint)),
          ],
        ),
      ),
    );
  }
}

class _RunView extends ConsumerStatefulWidget {
  const _RunView({required this.runId});

  final String runId;

  @override
  ConsumerState<_RunView> createState() => _RunViewState();
}

class _RunViewState extends ConsumerState<_RunView> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    ref.watch(delegateRunsProvider);
    final run = ref.read(delegateRunsProvider.notifier).byId(widget.runId);
    if (run == null) {
      return const PageScaffold(title: 'Delegate', showBack: true, body: Center(child: Text('This run is gone.')));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients && run.running) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
    final pad = context.isCompact ? Space.md : Space.lg;
    return PageScaffold(
      title: run.agent.label,
      subtitle: '${run.serverName} · ${run.cwd} · ${run.autonomy.label.toLowerCase()}',
      showBack: true,
      actions: [
        if (run.running)
          TextButton(onPressed: () => ref.read(delegateRunsProvider.notifier).stop(run.id), child: const Text('Stop')),
      ],
      body: Column(
        children: [
          Expanded(
            child: ListView(
              controller: _scroll,
              padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.lg),
              children: [
                for (final t in run.turns) ...[
                  _PromptBubble(t.prompt),
                  ..._events(context, t.events),
                ],
                if (run.running)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Row(
                      children: [
                        const StatusDot(tone: Tone.accent, pulse: true),
                        Text('${run.agent.binary} is working on ${run.serverName}…', style: SlashTheme.mono(size: 12, color: p.textMuted)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (!run.running && run.sessionId != null)
            SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(pad, 0, pad, Space.sm),
                child: Composer(
                  hint: 'Follow up with ${run.agent.label}…',
                  onSubmit: (text) => ref.read(delegateRunsProvider.notifier).followUp(run.id, text),
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _events(BuildContext context, List<CliEvent> events) {
    final p = context.palette;
    final results = <String, CliToolResult>{for (final e in events.whereType<CliToolResult>()) e.id: e};
    final shownResults = <String>{};
    final out = <Widget>[];
    for (final e in events) {
      switch (e) {
        case CliStarted(:final model, :final tools):
          out.add(Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('session started${model == null ? '' : ' · $model'}${tools.isEmpty ? '' : ' · ${tools.length} tools'}',
                style: SlashTheme.mono(size: 11, color: p.textFaint)),
          ));
        case CliText(:final text, :final thinking):
          out.add(Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: thinking
                ? Text(text, style: TextStyle(color: p.textFaint, fontStyle: FontStyle.italic, fontSize: 13, height: 1.4))
                : MarkdownView(text),
          ));
        case CliToolCall(:final id, :final name, :final summary):
          final r = results[id];
          if (r != null) shownResults.add(id);
          out.add(_ToolStep(name: name, summary: summary, result: r));
        case CliToolResult(:final id):
          if (!shownResults.contains(id) && !events.any((x) => x is CliToolCall && x.id == id)) {
            out.add(_ToolStep(name: 'result', summary: '', result: e));
          }
        case CliFileChange(:final changes):
          out.add(Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final (path, kind) in changes)
                  Pill('${kind == 'add' ? '+' : (kind == 'delete' ? '−' : '~')} $path',
                      tone: kind == 'add' ? Tone.success : (kind == 'delete' ? Tone.danger : Tone.warning)),
              ],
            ),
          ));
        case CliDone(:final costUsd, :final turns, :final isError, :final inputTokens, :final outputTokens):
          out.add(Container(
            margin: const EdgeInsets.symmetric(vertical: 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(border: Border(left: BorderSide(color: isError ? p.danger : p.success, width: 2))),
            child: Text(
              [
                if (isError) 'stopped with an error' else 'done',
                if (turns != null) '$turns turns',
                if (inputTokens != null) '${inputTokens + (outputTokens ?? 0)} tokens',
                if (costUsd != null) '\$${costUsd.toStringAsFixed(3)}',
              ].join(' · '),
              style: SlashTheme.mono(size: 11.5, color: isError ? p.danger : p.textMuted),
            ),
          ));
        case CliError(:final message):
          out.add(Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(message, style: SlashTheme.mono(size: 12, color: p.danger)),
          ));
        case CliNoise(:final text):
          out.add(Text(text, maxLines: 3, overflow: TextOverflow.ellipsis, style: SlashTheme.mono(size: 10.5, color: p.textFaint)));
      }
    }
    return out;
  }
}

class _PromptBubble extends StatelessWidget {
  const _PromptBubble(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      margin: const EdgeInsets.only(top: 8, bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: p.raised, borderRadius: const BorderRadius.all(Radii.lg), border: Border.all(color: p.border)),
      child: Text(text, style: const TextStyle(height: 1.4)),
    );
  }
}

class _ToolStep extends StatefulWidget {
  const _ToolStep({required this.name, required this.summary, this.result});

  final String name;
  final String summary;
  final CliToolResult? result;

  @override
  State<_ToolStep> createState() => _ToolStepState();
}

class _ToolStepState extends State<_ToolStep> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final r = widget.result;
    final tone = r == null ? p.textFaint : (r.isError ? p.danger : p.success);
    return InkWell(
      onTap: r == null ? null : () => setState(() => _open = !_open),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 14,
                  child: Text(r == null ? '·' : (r.isError ? '✕' : '✓'), style: SlashTheme.mono(size: 12, color: tone, height: 1.45)),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: '${widget.name} ', style: TextStyle(color: p.accent)),
                      TextSpan(text: widget.summary, style: TextStyle(color: p.textMuted)),
                    ]),
                    maxLines: _open ? null : 2,
                    overflow: _open ? null : TextOverflow.ellipsis,
                    style: SlashTheme.mono(size: 12, height: 1.45),
                  ),
                ),
                if (r?.exitCode case final code? when code != 0) Text(' exit $code', style: SlashTheme.mono(size: 11, color: p.danger)),
              ],
            ),
            if (_open && r != null && r.output.trim().isNotEmpty)
              Container(
                margin: const EdgeInsets.only(left: 14, top: 6),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: p.surface, border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.md)),
                child: SelectableText(
                  r.output.length > 6000 ? '${r.output.substring(0, 6000)}\n…' : r.output.trimRight(),
                  style: SlashTheme.mono(size: 11, color: p.text, height: 1.45),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
