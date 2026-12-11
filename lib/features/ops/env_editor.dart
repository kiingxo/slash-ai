import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../ops/audit.dart';
import '../../ops/containers.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import 'ops_widgets.dart';

/// Opens the service's `.env` for editing. Saving keeps a backup beside it,
/// then offers to recreate the service so it picks the change up.
Future<void> showEnvEditor(BuildContext context, ServerProfile server, ContainerDetail detail) =>
    showOpsSheet<void>(
      context,
      title: '.env · ${detail.composeService}',
      dismissible: false,
      builder: (_) => SheetBody(child: _EnvEditor(server: server, detail: detail)),
    );

class _EnvEditor extends ConsumerStatefulWidget {
  const _EnvEditor({required this.server, required this.detail});

  final ServerProfile server;
  final ContainerDetail detail;

  @override
  ConsumerState<_EnvEditor> createState() => _EnvEditorState();
}

class _EnvEditorState extends ConsumerState<_EnvEditor> {
  final _text = TextEditingController();
  String? _original;
  String? _error;
  var _missing = false;
  var _saving = false;

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final conn = await ref.read(sshPoolProvider).connect(widget.server.id);
      final r = await conn.run(envReadCommand(widget.detail), timeout: const Duration(seconds: 20));
      if (!mounted) return;
      if (r.exitCode == 3) {
        setState(() => _missing = true);
      } else if (!r.ok) {
        setState(() => _error = r.stderr.trim().isEmpty ? 'Could not read the file.' : r.stderr.trim());
      } else {
        setState(() {
          _original = r.stdout;
          _text.text = r.stdout;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _save() async {
    final before = _original!;
    var after = _text.text;
    if (after.isNotEmpty && !after.endsWith('\n')) after += '\n';
    final diff = envDiff(before, after);
    final summary = [
      for (final k in diff.added) '+ $k',
      for (final k in diff.changed) '~ $k',
      for (final k in diff.removed) '− $k',
    ];
    final ok = await confirm(
      context,
      title: 'Save .env?',
      message:
          'Writes ${envFilePath(widget.detail)} on ${widget.server.name}. '
          'The current file is kept as .env.slash.bak.\n\n'
          '${summary.isEmpty ? 'Only comments or spacing change.' : summary.join('\n')}',
      confirmLabel: 'Save',
    );
    if (!ok || !mounted) return;
    setState(() => _saving = true);
    try {
      final cmd = envWriteCommand(widget.detail);
      final conn = await ref.read(sshPoolProvider).connect(widget.server.id);
      final r = await conn.runRaw(cmd, stdin: utf8.encode(after), timeout: const Duration(seconds: 30));
      ref.read(auditLogProvider.notifier).record(
        serverId: widget.server.id,
        serverName: widget.server.name,
        source: AuditSource.action,
        command: cmd,
        exitCode: r.exitCode,
        elapsed: r.elapsed,
        context: summary.isEmpty ? null : 'keys: ${summary.join(', ')}',
      );
      if (!mounted) return;
      if (r.exitCode != 0) {
        setState(() => _saving = false);
        final err = r.stderrText.trim();
        showToast(context, err.isEmpty ? 'Could not write the file.' : err, tone: Tone.danger);
        return;
      }
      _original = after;
      setState(() => _saving = false);
      showToast(context, 'Saved .env', tone: Tone.success);
      await runConfirmed(
        context,
        ref,
        server: widget.server,
        title: 'Recreate ${widget.detail.composeService} now?',
        command: () => applyEnvCommand(widget.detail),
        confirmLabel: 'Recreate',
        destructive: true,
        note: 'The service only reads its environment when it starts. Other services keep running.',
        timeout: const Duration(minutes: 5),
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      showToast(context, '$e', tone: Tone.danger);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final note = TextStyle(fontSize: 12, color: p.textFaint);
    if (_missing) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'There is no .env in ${widget.detail.workingDir}. This service takes its environment from its compose '
            'file, so change it there and redeploy.',
            style: TextStyle(fontSize: 13, color: p.textMuted),
          ),
          const SizedBox(height: Space.lg),
          OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        ],
      );
    }
    if (_error != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(_error!, style: SlashTheme.mono(size: 12, color: p.danger)),
          const SizedBox(height: Space.lg),
          OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        ],
      );
    }
    if (_original == null) return const LinearProgressIndicator(minHeight: 1);

    final errors = envLineErrors(_text.text);
    final changed = _text.text != _original;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(envFilePath(widget.detail), style: SlashTheme.mono(size: 11.5, color: p.textFaint)),
        const SizedBox(height: Space.sm),
        TextField(
          controller: _text,
          maxLines: 16,
          minLines: 8,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.multiline,
          style: SlashTheme.mono(size: 12.5, color: p.text),
          decoration: const InputDecoration(hintText: 'KEY=value'),
        ),
        const SizedBox(height: Space.sm),
        if (errors.isNotEmpty)
          Text(
            'Line${errors.length == 1 ? '' : 's'} ${errors.take(5).join(', ')} '
            '${errors.length == 1 ? 'is' : 'are'} not KEY=value.',
            style: TextStyle(fontSize: 12, color: p.danger),
          )
        else
          Text(
            'Compose reads this file when it starts the service. Saving keeps the old file as .env.slash.bak.',
            style: note,
          ),
        const SizedBox(height: Space.lg),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: _saving ? null : () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
            ),
            const SizedBox(width: Space.sm),
            Expanded(
              child: FilledButton(
                onPressed: !changed || errors.isNotEmpty || _saving ? null : _save,
                child: Text(_saving ? 'Saving…' : 'Save'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
