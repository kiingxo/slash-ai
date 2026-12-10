import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../design/design.dart';
import '../../env/env_state.dart';
import '../../env/environment.dart';
import '../../github/github_state.dart';
import '../../ops/ops_state.dart';
import '../../sandbox/workspace_env.dart';
import '../changes/changes_state.dart';
import '../shell/page_scaffold.dart';

/// The repository checked out on this phone: what changed, and a terminal
/// that runs in the sandbox, natively, or on one of your servers.
class WorkspacePage extends ConsumerWidget {
  const WorkspacePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ws = ref.watch(workspaceProvider);
    final local = ref.watch(localWorkspaceProvider);
    final p = context.palette;
    return PageScaffold(
      title: 'Workspace',
      subtitle: ws == null ? 'no repository' : '${ws.ref.fullName} · ${ws.branch}',
      showBack: true,
      actions: [
        if (local.phase == WorkspacePhase.ready)
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_horiz_rounded),
            onSelected: (v) async {
              if (v == 'fresh') {
                final ok = await confirm(context, title: 'Check out again?', message: 'Local changes that aren’t shipped are lost.', destructive: true, confirmLabel: 'Check out');
                if (ok) await ref.read(localWorkspaceProvider.notifier).checkout();
              } else if (v == 'remove') {
                final ok = await confirm(context, title: 'Remove the checkout?', message: 'Deletes the files from this phone.', destructive: true, confirmLabel: 'Remove');
                if (ok) await ref.read(localWorkspaceProvider.notifier).remove();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'fresh', child: Text('Fresh checkout')),
              PopupMenuItem(value: 'remove', child: Text('Remove from phone')),
            ],
          ),
      ],
      body: switch (local.phase) {
        WorkspacePhase.unavailable => EmptyState(icon: Icons.phone_iphone_rounded, title: 'Needs the app', message: local.error ?? ''),
        WorkspacePhase.none || WorkspacePhase.failed => Center(
          child: Padding(
            padding: const EdgeInsets.all(Space.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                EmptyState(
                  icon: Icons.download_rounded,
                  title: ws == null ? 'Pick a repository' : 'Check out ${ws.ref.name}',
                  message: local.error ??
                      'Downloads ${ws?.branch ?? 'the branch'} into this phone’s storage. The agent edits real files here, '
                          'runs commands in a sandboxed shell, and hands builds to your servers.',
                ),
                const SizedBox(height: Space.lg),
                if (ws != null)
                  FilledButton(onPressed: () => ref.read(localWorkspaceProvider.notifier).checkout(), child: const Text('Check out')),
              ],
            ),
          ),
        ),
        WorkspacePhase.checkingOut => Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2, color: p.accent)),
              const SizedBox(height: Space.md),
              Text(
                [local.progress?.stage ?? 'Working', if ((local.progress?.total ?? 0) > 0) '${local.progress!.done}/${local.progress!.total}'].join(' · '),
                style: SlashTheme.mono(size: 12, color: p.textMuted),
              ),
            ],
          ),
        ),
        WorkspacePhase.ready => _Ready(env: local.env!),
      },
    );
  }
}

class _Ready extends ConsumerStatefulWidget {
  const _Ready({required this.env});

  final WorkspaceEnvironment env;

  @override
  ConsumerState<_Ready> createState() => _ReadyState();
}

class _Line {
  const _Line(this.command, this.result, this.where);

  final String command;
  final ExecResult? result;
  final String where;
}

class _ReadyState extends ConsumerState<_Ready> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _lines = <_Line>[];
  List<FileStatus>? _status;
  String _runner = 'sandbox';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final st = await widget.env.status();
    await ref.read(changesProvider.notifier).syncFromWorkspace();
    if (mounted) setState(() => _status = st);
  }

  Future<void> _run() async {
    final cmd = _input.text.trim();
    if (cmd.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _busy = true;
      _lines.add(_Line(cmd, null, _runner));
    });
    ExecResult r;
    try {
      if (_runner == 'sandbox') {
        r = await widget.env.exec(cmd);
      } else {
        final server = ref.read(serversProvider).firstWhere((s) => s.id == _runner);
        r = await widget.env.runOnServer(ref.read(sshPoolProvider), server, cmd, subdir: widget.env.shell.cwd);
      }
    } on Object catch (e) {
      r = ExecResult(exitCode: 1, stdout: '', stderr: '$e');
    }
    if (!mounted) return;
    setState(() {
      _lines[_lines.length - 1] = _Line(cmd, r, _runner);
      _busy = false;
    });
    await _refresh();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    if (_scroll.hasClients) _scroll.animateTo(_scroll.position.maxScrollExtent, duration: Motion.fast, curve: Motion.curve);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final status = _status;
    return Column(
      children: [
        Expanded(
          child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
            children: [
              SectionHeader(
                'changes',
                trailing: status == null || status.isEmpty ? null : SectionLink('ship', onTap: () => context.push(Routes.changes)),
              ),
              if (status == null)
                const LinearProgressIndicator(minHeight: 1)
              else if (status.isEmpty)
                Text('Working tree clean · base ${widget.env.baseSha.substring(0, 7)}', style: SlashTheme.mono(size: 12, color: p.textFaint))
              else
                DecoratedBox(
                  decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
                  child: Column(
                    children: [
                      for (final (i, f) in status.take(40).indexed) ...[
                        if (i > 0) Divider(height: 1, color: p.border),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          child: Row(
                            children: [
                              Text(f.code, style: SlashTheme.mono(size: 12, color: f.state == FileState.deleted ? p.danger : f.state == FileState.added ? p.success : p.accent)),
                              const SizedBox(width: 12),
                              Expanded(child: Text(f.path, maxLines: 1, overflow: TextOverflow.ellipsis, style: SlashTheme.mono(size: 12.5, color: p.text))),
                              if (f.binary) Text('bin', style: SlashTheme.mono(size: 11, color: p.textFaint)),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              SectionHeader('terminal', trailing: Text(widget.env.cwd, style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
              if (_lines.isEmpty)
                Text(
                  'ls, cat, grep, rg, find, sed, diff, git status/diff and more run in a sandbox jailed to this checkout.'
                  '${WorkspaceEnvironment.canRunNative ? ' Anything else runs natively on this device.' : ''}'
                  '${servers.isEmpty ? '' : ' Pick a server below to build and test with real toolchains.'}',
                  style: TextStyle(color: p.textFaint, height: 1.45),
                ),
              for (final l in _lines) _Output(line: l),
            ],
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(color: p.canvas, border: Border(top: BorderSide(color: p.border))),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.md, Space.sm),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (servers.isNotEmpty)
                    SizedBox(
                      height: 32,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        children: [
                          for (final (id, label) in [('sandbox', 'sandbox'), for (final s in servers) (s.id, s.name)])
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: ChoiceChip(
                                label: Text(label, style: SlashTheme.mono(size: 11.5)),
                                selected: _runner == id,
                                onSelected: (_) => setState(() => _runner = id),
                              ),
                            ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Text(_runner == 'sandbox' ? '\$' : '⇡', style: SlashTheme.mono(size: 15, color: p.accent)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _input,
                          onSubmitted: (_) => _run(),
                          autocorrect: false,
                          enableSuggestions: false,
                          style: SlashTheme.mono(size: 13.5),
                          decoration: const InputDecoration(
                            hintText: 'command',
                            filled: false,
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                          ),
                        ),
                      ),
                      if (_busy)
                        SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 1.6, color: p.accent))
                      else
                        IconButton(onPressed: _run, icon: Icon(Icons.keyboard_return_rounded, color: p.accent)),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Output extends StatelessWidget {
  const _Output({required this.line});

  final _Line line;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final r = line.result;
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text.rich(
            TextSpan(children: [
              TextSpan(text: line.where == 'sandbox' ? '\$ ' : '⇡ ', style: TextStyle(color: p.accent)),
              TextSpan(text: line.command),
              if (r != null) TextSpan(text: '   ${r.exitCode == 0 ? '✓' : '✗ ${r.exitCode}'} ${(r.elapsed.inMilliseconds / 1000).toStringAsFixed(1)}s', style: TextStyle(color: r.exitCode == 0 ? p.textFaint : p.danger)),
            ]),
            style: SlashTheme.mono(size: 12.5, color: p.text),
          ),
          if (r != null && r.combined.isNotEmpty) ...[
            const SizedBox(height: 4),
            SelectableText(r.combined, style: SlashTheme.mono(size: 12, color: p.textMuted, height: 1.45)),
          ],
        ],
      ),
    );
  }
}
