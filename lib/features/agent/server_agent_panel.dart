import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../core/util/line_diff.dart';
import '../../design/design.dart';
import '../../env/command_policy.dart';
import '../../env/env_state.dart';
import '../../env/environment.dart';
import '../../ops/models.dart';
import 'agent_state.dart';
import 'agent_widgets.dart';
import 'env_picker.dart';

/// The agent's side of a server page: ask it to act here, set how much it
/// may do alone, see what it has learned, and undo what it changed.
class ServerAgentPanel extends ConsumerWidget {
  const ServerAgentPanel({super.key, required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final envId = 'server:${server.id}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('agent', accent: true),
        Composer(
          hint: 'Tell Slash what to do on ${server.name}…',
          onSubmit: (text) {
            if (ref.read(llmProvider) == null) {
              showToast(context, 'Add an AI provider in Settings first.', tone: Tone.warning);
              return;
            }
            final id = startAgent(ref, mode: AgentMode.ops, prompt: text, target: serverTarget(server.id), title: null);
            context.go(Routes.agentSession(id));
          },
        ),
        const SizedBox(height: Space.sm),
        _Quick(server: server),
        const SizedBox(height: Space.md),
        _PolicyPicker(envId: envId),
        _DossierSection(envId: envId, serverName: server.name),
        _JournalSection(envId: envId),
        const SizedBox(height: Space.sm),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => context.go(Routes.audit(server: server.id)),
            icon: const Icon(Icons.receipt_long_outlined, size: 18),
            label: const Text('Every command run here →'),
          ),
        ),
      ],
    );
  }
}

class _Quick extends ConsumerWidget {
  const _Quick({required this.server});

  final ServerProfile server;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final asks = [
      ('Health check', 'Check the health of this server and fix anything that is clearly broken.'),
      ('Why slow?', 'This server feels slow. Find out why with evidence and propose fixes.'),
      ('Security audit', 'Audit this server: open ports, SSH config, pending security updates, failed units, world-writable files in web roots. Report and propose fixes.'),
      ('Map it', 'Map this server: what runs here (services, containers, ports), where configs and logs live, how apps are deployed. Save the key facts with remember.'),
      ('Free disk', 'Free up disk space safely: find what is using it, propose what to clean, and only remove caches, old logs and unused images after asking.'),
    ];
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final (label, prompt) in asks)
          InkWell(
            borderRadius: const BorderRadius.all(Radii.sm),
            onTap: () {
              if (ref.read(llmProvider) == null) {
                showToast(context, 'Add an AI provider in Settings first.', tone: Tone.warning);
                return;
              }
              final id = startAgent(ref, mode: AgentMode.ops, prompt: prompt, target: serverTarget(server.id), title: '$label · ${server.name}');
              context.go(Routes.agentSession(id));
            },
            child: Container(
              constraints: const BoxConstraints(minHeight: 36),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: p.border),
                borderRadius: const BorderRadius.all(Radii.sm),
              ),
              child: Text('↳ $label', style: SlashTheme.mono(size: 12, color: p.textMuted, height: 1.2)),
            ),
          ),
      ],
    );
  }
}

class _PolicyPicker extends ConsumerWidget {
  const _PolicyPicker({required this.envId});

  final String envId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final policy = ref.watch(execPoliciesProvider.select((m) => m[envId] ?? ExecPolicy.autoReadOnly));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('autonomy'),
        DecoratedBox(
          decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
          child: Column(
            children: [
              for (final (i, pol) in ExecPolicy.values.indexed) ...[
                if (i > 0) Divider(height: 1, color: p.border),
                InkWell(
                  onTap: () => ref.read(execPoliciesProvider.notifier).set(envId, pol),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(
                      children: [
                        Container(
                          width: 16,
                          height: 16,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: pol == policy ? p.accent : p.borderStrong, width: pol == policy ? 5 : 1.5),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(pol.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                              const SizedBox(height: 2),
                              Text(pol.blurb, style: TextStyle(color: p.textMuted, fontSize: 13)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _DossierSection extends ConsumerWidget {
  const _DossierSection({required this.envId, required this.serverName});

  final String envId;
  final String serverName;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final text = ref.watch(dossiersProvider.select((m) => m[envId] ?? ''));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('dossier', trailing: SectionLink('edit', onTap: () => _edit(context, ref, text))),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: p.surface,
            border: Border.all(color: p.border),
            borderRadius: const BorderRadius.all(Radii.lg),
          ),
          child: text.isEmpty
              ? Text(
                  'Nothing learned yet. Run “Map it” and the agent will record what runs on $serverName, '
                  'where configs and logs live and how deploys work. Every session here starts with it.',
                  style: TextStyle(color: p.textMuted, height: 1.45),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final line in text.split('\n').where((l) => l.trim().isNotEmpty))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('·  ', style: SlashTheme.mono(size: 13, color: p.accent)),
                            Expanded(child: Text(line.replaceFirst(RegExp(r'^\s*[-*]\s*'), ''), style: const TextStyle(fontSize: 13.5, height: 1.4))),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  Future<void> _edit(BuildContext context, WidgetRef ref, String text) async {
    final controller = TextEditingController(text: text);
    final saved = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => Padding(
        padding: EdgeInsets.fromLTRB(Space.lg, Space.lg, Space.lg, MediaQuery.viewInsetsOf(context).bottom + Space.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Dossier · $serverName', style: context.text.titleMedium),
            const SizedBox(height: 4),
            Text('One fact per line. The agent reads this at the start of every session here.', style: TextStyle(color: context.palette.textMuted)),
            const SizedBox(height: Space.md),
            TextField(controller: controller, maxLines: 12, minLines: 6, style: SlashTheme.mono(size: 13)),
            const SizedBox(height: Space.md),
            FilledButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (saved != null) ref.read(dossiersProvider.notifier).set(envId, saved);
  }
}

class _JournalSection extends ConsumerWidget {
  const _JournalSection({required this.envId});

  final String envId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    ref.watch(journalRevisionProvider);
    final journal = ref.read(journalProvider(envId));
    final entries = journal.entries.reversed.take(30).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('changes', trailing: Text('${journal.entries.length}', style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
        if (entries.isEmpty)
          Text('Files the agent changes here show up with a diff and one-tap undo.', style: TextStyle(color: p.textFaint))
        else
          DecoratedBox(
            decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
            child: ClipRRect(
              borderRadius: const BorderRadius.all(Radii.lg),
              child: Column(
                children: [
                  for (final (i, e) in entries.indexed) ...[
                    if (i > 0) Divider(height: 1, color: p.border),
                    _JournalRow(envId: envId, entry: e),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _JournalRow extends ConsumerWidget {
  const _JournalRow({required this.envId, required this.entry});

  final String envId;
  final JournalEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final d = LineDiff.compute(entry.before ?? '', entry.after ?? '');
    final tag = entry.before == null ? 'new' : entry.after == null ? 'del' : 'edit';
    return InkWell(
      onTap: () => _show(context, ref),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            SizedBox(width: 44, child: Align(alignment: Alignment.centerLeft, child: Pill(tag, tone: tag == 'del' ? Tone.danger : Tone.accent))),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(entry.path, maxLines: 1, overflow: TextOverflow.ellipsis, style: SlashTheme.mono(size: 12.5, color: p.text)),
                  const SizedBox(height: 2),
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: '+${d.additions} ', style: TextStyle(color: p.success)),
                      TextSpan(text: '−${d.deletions}', style: TextStyle(color: p.danger)),
                      TextSpan(text: '  ·  ${timeAgo(entry.at)}'),
                    ]),
                    style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.2),
                  ),
                ],
              ),
            ),
            TextButton(onPressed: () => _undo(context, ref), child: const Text('Undo')),
          ],
        ),
      ),
    );
  }

  Future<void> _undo(BuildContext context, WidgetRef ref) async {
    final ok = await confirm(
      context,
      title: 'Undo this change?',
      message: entry.before == null ? '${entry.path} will be deleted.' : '${entry.path} goes back to its previous content.',
      confirmLabel: 'Undo',
    );
    if (!ok) return;
    final env = envId.startsWith('server:') ? ref.read(serverEnvProvider(envId.substring(7))) : ref.read(localWorkspaceProvider).env;
    try {
      await env?.undo(entry);
      if (context.mounted) showToast(context, 'Reverted ${entry.path}', tone: Tone.success);
    } on Object catch (e) {
      if (context.mounted) showToast(context, 'Undo failed: $e', tone: Tone.danger);
    }
  }

  void _show(BuildContext context, WidgetRef ref) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (context) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.8,
      builder: (context, scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.all(Space.lg),
        children: [
          Text(entry.path, style: SlashTheme.mono(size: 13, color: context.palette.text)),
          if (entry.backup != null) ...[
            const SizedBox(height: 4),
            Text('backup: ${entry.backup}', style: SlashTheme.mono(size: 11, color: context.palette.textFaint)),
          ],
          const SizedBox(height: Space.md),
          DiffView.compare(before: entry.before ?? '', after: entry.after ?? ''),
        ],
      ),
    ),
  );
}
