import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../kit/kit_state.dart';
import '../../kit/kit_tools.dart';
import '../../ops/ops_state.dart';
import '../agent/agent_state.dart';
import '../agent/env_picker.dart';
import '../shell/page_scaffold.dart';
import 'console.dart';

class KitToolPage extends ConsumerStatefulWidget {
  const KitToolPage({super.key, required this.toolId, this.input});

  final String toolId;
  final String? input;

  @override
  ConsumerState<KitToolPage> createState() => _KitToolPageState();
}

class _KitToolPageState extends ConsumerState<KitToolPage> {
  late final _input = TextEditingController(text: widget.input ?? '');

  /// null = this phone.
  String? _from;
  bool _running = false;

  KitTool? get _tool => kitTool(widget.toolId);

  @override
  void initState() {
    super.initState();
    final t = _tool;
    if (t != null && !t.phone) _from = ref.read(serversProvider).firstOrNull?.id;
    if (widget.input != null && t != null) WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final t = _tool!;
    if (t.needsInput && _input.text.trim().isEmpty) {
      _input.text = t.example;
      if (t.example.isEmpty) return;
    }
    if (!t.phone && _from == null) {
      showToast(context, 'Add a server first: this probe runs on a server.', tone: Tone.warning);
      return;
    }
    setState(() => _running = true);
    FocusScope.of(context).unfocus();
    await ref.read(kitConsoleProvider.notifier).run(t, _input.text, serverId: _from);
    if (mounted) setState(() => _running = false);
  }

  void _askAgent(KitEntry e) {
    final server = _from;
    final id = startAgent(
      ref,
      mode: AgentMode.ops,
      target: server == null ? null : serverTarget(server),
      prompt:
          'I ran this from ${e.where}:\n\n```\n${e.transcript}\n```\n\n'
          'What does it tell us? Point out anything wrong or risky, then run whatever checks would confirm it.',
    );
    context.go(Routes.agentSession(id));
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final t = _tool;
    if (t == null) {
      return const PageScaffold(
        title: 'Kit',
        showBack: true,
        body: Center(child: Text('Unknown tool')),
      );
    }
    final servers = ref.watch(serversProvider);
    final runs = ref.watch(kitConsoleProvider).where((e) => e.tool.id == t.id).toList();
    final pad = context.isCompact ? Space.md : Space.lg;
    return PageScaffold(
      title: t.title,
      subtitle: t.blurb,
      showBack: true,
      body: ListView(
        padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
        children: [
          if (t.needsInput || t.hint.isNotEmpty)
            TextField(
              controller: _input,
              autofocus: widget.input == null && t.needsInput,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.go,
              onSubmitted: (_) => _run(),
              maxLines: t.id == 'jwt' || t.id == 'transform' ? 4 : 1,
              minLines: 1,
              style: SlashTheme.mono(size: 14, color: p.text),
              decoration: InputDecoration(
                hintText: t.example.isEmpty ? t.hint : '${t.hint} — e.g. ${t.example}',
                prefixIcon: Padding(
                  padding: const EdgeInsets.only(left: 14, right: 6, top: 12),
                  child: Text('>', style: SlashTheme.mono(size: 15, color: p.accent)),
                ),
                prefixIconConstraints: const BoxConstraints(),
              ),
            ),
          if (t.server && servers.isNotEmpty) ...[
            const SizedBox(height: 10),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  Text('from ', style: SlashTheme.mono(size: 12, color: p.textFaint)),
                  if (t.phone)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        avatar: const Icon(Icons.smartphone_rounded, size: 16),
                        label: const Text('this phone'),
                        selected: _from == null,
                        onSelected: (_) => setState(() => _from = null),
                      ),
                    ),
                  for (final s in servers)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        avatar: const Icon(Icons.dns_rounded, size: 16),
                        label: Text(s.name),
                        selected: _from == s.id,
                        onSelected: (_) => setState(() => _from = s.id),
                      ),
                    ),
                ],
              ),
            ),
          ] else if (!t.phone && servers.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'This probe runs on one of your servers. Add a server in Fleet first.',
                style: TextStyle(color: p.warning),
              ),
            ),
          const SizedBox(height: Space.md),
          FilledButton.icon(
            onPressed: _running ? null : _run,
            icon: _running
                ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.play_arrow_rounded),
            label: Text(_running ? 'Running…' : 'Run'),
          ),
          const SizedBox(height: Space.lg),
          for (final e in runs)
            KitConsoleBlock(
              entry: e,
              actions: [
                if (!e.running) ...[
                  IconButton(
                    tooltip: 'Copy',
                    visualDensity: VisualDensity.compact,
                    iconSize: 16,
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: e.transcript));
                      showToast(context, 'Copied');
                    },
                    icon: const Icon(Icons.copy_rounded),
                  ),
                  IconButton(
                    tooltip: 'Ask the agent about this',
                    visualDensity: VisualDensity.compact,
                    iconSize: 16,
                    onPressed: () => _askAgent(e),
                    icon: Icon(Icons.auto_awesome_rounded, color: p.accent),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}
