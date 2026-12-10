import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ops/audit.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import 'ops_logic.dart';
import 'ops_widgets.dart';

/// Saved runbooks with run / edit / delete.
class RunbooksView extends ConsumerWidget {
  const RunbooksView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final runbooks = ref.watch(runbooksProvider);
    final servers = ref.watch(serversProvider);
    if (runbooks.isEmpty) {
      return EmptyState(
        icon: Icons.playlist_play_rounded,
        title: 'No runbooks',
        message: 'Save the command sequences you run often — deploys, cleanups, health checks — and run them on any server with one tap.',
        action: FilledButton.icon(
          onPressed: () => showRunbookEditor(context),
          icon: const Icon(Icons.add_rounded),
          label: const Text('New runbook'),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, 96),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: RuledList(
              children: [
                for (final r in runbooks)
                  _RunbookRow(
                    runbook: r,
                    target: r.serverId == null ? null : servers.where((s) => s.id == r.serverId).firstOrNull,
                    canRun: servers.isNotEmpty,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// One runbook: name and a one-line summary; tap to see its commands.
class _RunbookRow extends ConsumerStatefulWidget {
  const _RunbookRow({required this.runbook, required this.target, required this.canRun});

  final Runbook runbook;
  final ServerProfile? target;
  final bool canRun;

  @override
  ConsumerState<_RunbookRow> createState() => _RunbookRowState();
}

class _RunbookRowState extends ConsumerState<_RunbookRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final runbook = widget.runbook;
    final meta = [
      '${runbook.steps.length} step${runbook.steps.length == 1 ? '' : 's'}',
      runbook.stopOnError ? 'stops on error' : 'continues on error',
      ?widget.target?.name,
    ].join(' · ');
    return InkWell(
      onTap: () => setState(() => _open = !_open),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.md, 10, 0, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        runbook.name,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _open || runbook.description.isEmpty ? meta : runbook.description,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SlashTheme.mono(size: 11, color: p.textFaint),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Run',
                  onPressed: widget.canRun ? () => showRunbookRunner(context, runbook) : null,
                  icon: Icon(Icons.play_arrow_rounded, color: widget.canRun ? p.accent : p.textFaint),
                ),
                PopupMenuButton<String>(
                  tooltip: 'More',
                  onSelected: (v) async {
                    if (v == 'edit') await showRunbookEditor(context, runbook: runbook);
                    if (v == 'delete' && context.mounted) {
                      final ok = await confirm(
                        context,
                        title: 'Delete "${runbook.name}"?',
                        message: 'The runbook is removed from this device. Nothing runs.',
                        confirmLabel: 'Delete',
                        destructive: true,
                      );
                      if (ok) await ref.read(runbooksProvider.notifier).remove(runbook.id);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'edit',
                      child: ListTile(leading: Icon(Icons.edit_rounded), title: Text('Edit'), dense: true),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: ListTile(leading: Icon(Icons.delete_outline_rounded), title: Text('Delete'), dense: true),
                    ),
                  ],
                ),
              ],
            ),
            if (_open) ...[
              if (runbook.description.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4, right: Space.md),
                  child: Text(runbook.description, style: TextStyle(color: p.textMuted, fontSize: 13)),
                ),
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(0, Space.sm, Space.md, 0),
                padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
                decoration: BoxDecoration(
                  color: p.canvas,
                  borderRadius: const BorderRadius.all(Radii.md),
                  border: Border.all(color: p.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final s in runbook.steps)
                      Text('\$ $s', style: SlashTheme.mono(size: 11.5, color: p.textMuted)),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Editor
// ---------------------------------------------------------------------------

Future<void> showRunbookEditor(BuildContext context, {Runbook? runbook}) => showOpsSheet<void>(
  context,
  title: runbook == null ? 'New runbook' : 'Edit runbook',
  dismissible: false,
  builder: (_) => _RunbookEditor(runbook: runbook),
);

class _RunbookEditor extends ConsumerStatefulWidget {
  const _RunbookEditor({this.runbook});

  final Runbook? runbook;

  @override
  ConsumerState<_RunbookEditor> createState() => _RunbookEditorState();
}

class _RunbookEditorState extends ConsumerState<_RunbookEditor> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.runbook?.name);
  late final _description = TextEditingController(text: widget.runbook?.description);
  late final _steps = TextEditingController(text: stepsToText(widget.runbook?.steps ?? const []));
  late bool _stopOnError = widget.runbook?.stopOnError ?? true;
  late String? _serverId = widget.runbook?.serverId;

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    _steps.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    await ref
        .read(runbooksProvider.notifier)
        .upsert(
          Runbook(
            id: widget.runbook?.id ?? newId(),
            name: _name.text.trim(),
            description: _description.text.trim(),
            steps: parseSteps(_steps.text),
            serverId: _serverId,
            stopOnError: _stopOnError,
          ),
        );
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final selected = servers.any((s) => s.id == _serverId) ? _serverId : null;
    return Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.lg),
              children: [
                TextFormField(
                  controller: _name,
                  autofocus: widget.runbook == null,
                  decoration: const InputDecoration(labelText: 'Name', hintText: 'Deploy API'),
                  validator: (v) => (v ?? '').trim().isEmpty ? 'Give it a name' : null,
                ),
                const SizedBox(height: Space.md),
                TextFormField(
                  controller: _description,
                  decoration: const InputDecoration(labelText: 'Description (optional)'),
                ),
                const SizedBox(height: Space.md),
                TextFormField(
                  controller: _steps,
                  minLines: 5,
                  maxLines: 14,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: SlashTheme.mono(size: 12.5, color: p.text),
                  decoration: const InputDecoration(
                    labelText: 'Steps',
                    alignLabelWithHint: true,
                    hintText: 'cd ~/app && git pull --ff-only\ndocker compose up -d',
                    helperText: 'One shell command per line. Lines starting with # are ignored.',
                  ),
                  validator: (v) => parseSteps(v ?? '').isEmpty ? 'Add at least one command' : null,
                ),
                const SizedBox(height: Space.sm),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _stopOnError,
                  onChanged: (v) => setState(() => _stopOnError = v),
                  title: const Text('Stop on first error'),
                  subtitle: Text(
                    'Skip the remaining steps when one exits non-zero',
                    style: TextStyle(color: p.textMuted, fontSize: 12.5),
                  ),
                ),
                const SizedBox(height: Space.sm),
                DropdownButtonFormField<String?>(
                  initialValue: selected,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Default server'),
                  items: [
                    const DropdownMenuItem<String?>(child: Text('Ask every time')),
                    for (final s in servers) DropdownMenuItem<String?>(value: s.id, child: Text(s.name)),
                  ],
                  onChanged: (v) => setState(() => _serverId = v),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.all(Space.md),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: p.border)),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                const SizedBox(width: Space.sm),
                FilledButton(onPressed: _save, child: const Text('Save runbook')),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Runner
// ---------------------------------------------------------------------------

Future<void> showRunbookRunner(BuildContext context, Runbook runbook, {String? serverId}) => showOpsSheet<void>(
  context,
  title: runbook.name,
  dismissible: false,
  builder: (_) => _RunbookRunner(runbook: runbook, serverId: serverId),
);

class _StepRun {
  _StepRun(this.command);

  final String command;
  StepStatus status = StepStatus.pending;
  CommandResult? result;
  String? error;
  bool expanded = false;
}

class _RunbookRunner extends ConsumerStatefulWidget {
  const _RunbookRunner({required this.runbook, this.serverId});

  final Runbook runbook;
  final String? serverId;

  @override
  ConsumerState<_RunbookRunner> createState() => _RunbookRunnerState();
}

class _RunbookRunnerState extends ConsumerState<_RunbookRunner> {
  late final _steps = [for (final s in widget.runbook.steps) _StepRun(s)];
  late String? _serverId = widget.serverId ?? widget.runbook.serverId;
  bool _running = false;
  bool _finished = false;
  bool _cancelled = false;

  ServerProfile? get _server => _serverId == null ? null : ref.read(serversProvider.notifier).byId(_serverId!);

  Future<void> _run() async {
    final server = _server;
    if (server == null) return;
    final ok = await confirm(
      context,
      title: 'Run "${widget.runbook.name}" on ${server.name}?',
      message:
          'These ${_steps.length} commands run in order on ${server.endpoint}'
          '${widget.runbook.stopOnError ? ', stopping at the first failure' : ''}:\n\n'
          '${describeCommands(widget.runbook.steps)}',
      confirmLabel: 'Run ${_steps.length} steps',
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() {
      _running = true;
      _finished = false;
      _cancelled = false;
      for (final s in _steps) {
        s
          ..status = StepStatus.pending
          ..result = null
          ..error = null
          ..expanded = false;
      }
    });
    var stop = false;
    for (final step in _steps) {
      if (!mounted) return;
      if (stop || _cancelled) {
        setState(() => step.status = StepStatus.skipped);
        continue;
      }
      setState(() => step.status = StepStatus.running);
      var success = false;
      try {
        final conn = await ref.read(sshPoolProvider).connect(server.id);
        final r = await conn.run(step.command, timeout: const Duration(minutes: 10));
        ref.read(auditLogProvider.notifier).record(
          serverId: server.id,
          serverName: server.name,
          source: AuditSource.runbook,
          command: step.command,
          exitCode: r.exitCode,
          elapsed: r.elapsed,
        );
        step.result = r;
        success = r.ok;
      } catch (e) {
        step.error = '$e';
      }
      if (!mounted) return;
      setState(() {
        step.status = success ? StepStatus.ok : StepStatus.failed;
        step.expanded = !success;
      });
      stop = shouldStopAfter(ok: success, stopOnError: widget.runbook.stopOnError);
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _finished = true;
    });
    ref.read(telemetryProvider(server.id).notifier).refresh().ignore();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final selected = servers.any((s) => s.id == _serverId) ? _serverId : null;
    final failed = _steps.where((s) => s.status == StepStatus.failed).length;
    final done = _steps.where((s) => s.status == StepStatus.ok || s.status == StepStatus.failed).length;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.sm),
          child: DropdownButtonFormField<String>(
            initialValue: selected,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Run on', prefixIcon: Icon(Icons.dns_rounded, size: 18)),
            items: [
              for (final s in servers)
                DropdownMenuItem(
                  value: s.id,
                  child: Text('${s.name}  ·  ${s.endpoint}', overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: _running ? null : (v) => setState(() => _serverId = v),
          ),
        ),
        if (_running || _finished)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: _steps.isEmpty ? 0 : done / _steps.length,
                    minHeight: 4,
                    color: failed > 0 ? p.danger : p.accent,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _running
                      ? 'Step ${(done + 1).clamp(1, _steps.length)} of ${_steps.length}${_cancelled ? ' · stopping after this step' : ''}'
                      : failed == 0
                      ? 'All ${_steps.length} steps succeeded'
                      : '$failed step${failed == 1 ? '' : 's'} failed',
                  style: TextStyle(fontSize: 12.5, color: !_running && failed > 0 ? p.danger : p.textMuted),
                ),
              ],
            ),
          ),
        Flexible(
          child: ListView.builder(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.lg),
            itemCount: _steps.length,
            itemBuilder: (context, i) => _StepTile(
              index: i,
              step: _steps[i],
              onToggle: () => setState(() => _steps[i].expanded = !_steps[i].expanded),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.all(Space.md),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: p.border)),
          ),
          child: Row(
            children: [
              if (_running)
                TextButton.icon(
                  onPressed: _cancelled ? null : () => setState(() => _cancelled = true),
                  icon: const Icon(Icons.stop_rounded),
                  label: const Text('Stop'),
                )
              else
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
              const Spacer(),
              FilledButton.icon(
                onPressed: _running || selected == null ? null : _run,
                icon: _running
                    ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(_finished ? Icons.replay_rounded : Icons.play_arrow_rounded),
                label: Text(_running ? 'Running…' : (_finished ? 'Run again' : 'Run')),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({required this.index, required this.step, required this.onToggle});

  final int index;
  final _StepRun step;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final (icon, color) = switch (step.status) {
      StepStatus.pending => (Icons.radio_button_unchecked_rounded, p.textFaint),
      StepStatus.running => (Icons.more_horiz_rounded, p.accent),
      StepStatus.ok => (Icons.check_circle_rounded, p.success),
      StepStatus.failed => (Icons.cancel_rounded, p.danger),
      StepStatus.skipped => (Icons.remove_circle_outline_rounded, p.textFaint),
    };
    final hasOutput = step.result != null || step.error != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.sm),
      child: Panel(
        padding: EdgeInsets.zero,
        borderColor: step.status == StepStatus.failed ? p.danger.withValues(alpha: 0.45) : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: hasOutput ? onToggle : null,
              borderRadius: const BorderRadius.all(Radii.lg),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 18,
                      child: step.status == StepStatus.running
                          ? Padding(
                              padding: const EdgeInsets.all(2),
                              child: CircularProgressIndicator(strokeWidth: 2, color: color),
                            )
                          : Icon(icon, size: 18, color: color),
                    ),
                    const SizedBox(width: Space.sm),
                    Text('${index + 1}', style: SlashTheme.mono(size: 11, color: p.textFaint)),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Text(
                        step.command,
                        style: SlashTheme.mono(
                          size: 12.5,
                          color: step.status == StepStatus.skipped ? p.textFaint : p.text,
                        ),
                        maxLines: step.expanded ? null : 1,
                        overflow: step.expanded ? null : TextOverflow.ellipsis,
                      ),
                    ),
                    if (step.result != null) ...[
                      const SizedBox(width: Space.sm),
                      Text(
                        step.result!.ok ? formatDuration(step.result!.elapsed) : 'exit ${step.result!.exitCode}',
                        style: SlashTheme.mono(size: 11, color: step.result!.ok ? p.textFaint : p.danger),
                      ),
                    ],
                    if (hasOutput)
                      Icon(
                        step.expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                        size: 18,
                        color: p.textFaint,
                      ),
                  ],
                ),
              ),
            ),
            if (step.expanded && hasOutput)
              Padding(
                padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.md),
                child: CodeBlock(code: step.result?.combined ?? step.error!, maxHeight: 260),
              ),
          ],
        ),
      ),
    );
  }
}
