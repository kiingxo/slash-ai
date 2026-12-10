import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ops/audit.dart';
import '../../design/design.dart';
import '../../env/command_policy.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../shell/page_scaffold.dart';

/// One server's result in a fleet run.
class FleetHit {
  FleetHit(this.server);

  final ServerProfile server;
  CommandResult? result;
  String? error;
  bool get done => result != null || error != null;

  /// What the comparison groups by: output with volatile noise removed.
  String get signature {
    final e = error;
    if (e != null) return 'error: $e';
    final r = result!;
    return '${r.exitCode}\u0000${normalizeOutput(r.stdout + r.stderr)}';
  }
}

/// Strips what legitimately differs between hosts (hostnames, IPs, PIDs,
/// timestamps, durations) so that "the same" output groups together.
String normalizeOutput(String s, {Iterable<String> hostnames = const []}) {
  var out = s;
  for (final h in hostnames) {
    if (h.length > 2) out = out.replaceAll(h, '‹host›');
  }
  return out
      .replaceAll(RegExp(r'\b\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:?\d\d)?'), '‹time›')
      .replaceAll(RegExp(r'\b\d\d:\d\d:\d\d\b'), '‹time›')
      .replaceAll(RegExp(r'\b\d{1,3}(\.\d{1,3}){3}\b'), '‹ip›')
      .replaceAll(RegExp(r'\bpid[ =:]*\d+', caseSensitive: false), 'pid ‹n›')
      .replaceAll(RegExp(r'\b\d+(\.\d+)?(ms|s|m|h|d)\b'), '‹dur›')
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .trim();
}

/// Groups hits by signature, largest group first; a group of one in a fleet
/// of many is the outlier worth looking at.
List<List<FleetHit>> groupHits(List<FleetHit> hits) {
  final groups = <String, List<FleetHit>>{};
  for (final h in hits.where((h) => h.done)) {
    groups.putIfAbsent(h.signature, () => []).add(h);
  }
  return groups.values.toList()..sort((a, b) => b.length.compareTo(a.length));
}

const _presets = [
  ('compare nginx.conf', 'cat /etc/nginx/nginx.conf'),
  ('compare sshd_config', "grep -Ev '^\\s*(#|\$)' /etc/ssh/sshd_config"),
  ('listening ports', "ss -ltnH | awk '{print \$4}' | sort -u"),
  ('uptime', 'uptime'),
  ('kernel', 'uname -r'),
  ('disk /', "df -h / | tail -1 | awk '{print \$5}'"),
  ('failed units', 'systemctl --failed --no-legend --plain | wc -l'),
  ('nginx -t', 'sudo -n nginx -t 2>&1 | tail -1'),
  ('pending updates', 'apt list --upgradable 2>/dev/null | tail -n +2 | wc -l'),
  ('docker ps', "docker ps --format '{{.Names}} {{.Status}}'"),
  ('openssl', 'openssl version'),
];

/// Run one command across the fleet and see where servers disagree.
class FleetRunPage extends ConsumerStatefulWidget {
  const FleetRunPage({super.key});

  @override
  ConsumerState<FleetRunPage> createState() => _FleetRunPageState();
}

class _FleetRunPageState extends ConsumerState<FleetRunPage> {
  final _cmd = TextEditingController();
  final _selected = <String>{};
  List<FleetHit> _hits = const [];
  bool _running = false;
  final _stopwatch = Stopwatch();

  @override
  void initState() {
    super.initState();
    _selected.addAll(ref.read(serversProvider).map((s) => s.id));
  }

  @override
  void dispose() {
    _cmd.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final command = _cmd.text.trim();
    if (command.isEmpty || _selected.isEmpty) return;
    final servers = ref.read(serversProvider).where((s) => _selected.contains(s.id)).toList();
    final cls = classifyCommand(command);
    if (cls != CommandClass.readOnly) {
      final ok = await confirm(
        context,
        title: cls == CommandClass.destructive
            ? 'Destructive command on ${servers.length} servers'
            : 'Change ${servers.length} servers?',
        message: '$command\n\nThis runs on: ${servers.map((s) => s.name).join(', ')}',
        confirmLabel: 'Run everywhere',
        destructive: cls == CommandClass.destructive,
      );
      if (!ok) return;
    }
    final pool = ref.read(sshPoolProvider);
    setState(() {
      _running = true;
      _hits = [for (final s in servers) FleetHit(s)];
    });
    _stopwatch
      ..reset()
      ..start();
    await Future.wait([
      for (final h in _hits)
        () async {
          try {
            final conn = await pool.connect(h.server.id);
            final r = h.result = await conn.run(command, timeout: const Duration(seconds: 60));
            ref.read(auditLogProvider.notifier).record(
              serverId: h.server.id,
              serverName: h.server.name,
              source: AuditSource.fleet,
              command: command,
              exitCode: r.exitCode,
              elapsed: r.elapsed,
            );
          } on Object catch (e) {
            h.error = '$e'.replaceFirst('SshException: ', '');
          }
          if (mounted) setState(() {});
        }(),
    ]);
    _stopwatch.stop();
    if (mounted) setState(() => _running = false);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final groups = groupHits(_hits);
    final pending = _hits.where((h) => !h.done).length;
    final pad = context.isCompact ? Space.md : Space.lg;
    final cls = _cmd.text.trim().isEmpty ? null : classifyCommand(_cmd.text.trim());
    return PageScaffold(
      title: 'Fleet run',
      subtitle: 'One command, every server, differences first',
      showBack: true,
      body: ListView(
        padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
        children: [
          TextField(
            controller: _cmd,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _run(),
            style: SlashTheme.mono(size: 14, color: p.text),
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              hintText: r'$ command to run everywhere',
              prefixIcon: Padding(
                padding: const EdgeInsets.all(12),
                child: Text('>_', style: SlashTheme.mono(size: 13, color: p.accent)),
              ),
              suffixIcon: cls == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.all(10),
                      child: Pill(
                        switch (cls) {
                          CommandClass.readOnly => 'read',
                          CommandClass.mutating => 'change',
                          CommandClass.destructive => 'danger',
                        },
                        tone: switch (cls) {
                          CommandClass.readOnly => Tone.success,
                          CommandClass.mutating => Tone.warning,
                          CommandClass.destructive => Tone.danger,
                        },
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final (label, cmd) in _presets)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ActionChip(
                      label: Text(label, style: SlashTheme.mono(size: 11.5, color: p.textMuted)),
                      onPressed: () => setState(() => _cmd.text = cmd),
                    ),
                  ),
              ],
            ),
          ),
          SectionHeader(
            'targets',
            trailing: SectionLink(
              _selected.length == servers.length ? 'none' : 'all',
              onTap: () => setState(() {
                if (_selected.length == servers.length) {
                  _selected.clear();
                } else {
                  _selected.addAll(servers.map((s) => s.id));
                }
              }),
            ),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final s in servers)
                FilterChip(
                  label: Text(s.name),
                  selected: _selected.contains(s.id),
                  onSelected: (v) => setState(() => v ? _selected.add(s.id) : _selected.remove(s.id)),
                ),
            ],
          ),
          const SizedBox(height: Space.md),
          FilledButton(
            onPressed: _running || _selected.isEmpty || _cmd.text.trim().isEmpty ? null : _run,
            child: Text(
              _running
                  ? 'Running on ${_hits.length - pending}/${_hits.length}…'
                  : 'Run on ${_selected.length} server${_selected.length == 1 ? '' : 's'}',
            ),
          ),
          if (_hits.isNotEmpty) ...[
            SectionHeader(
              groups.length <= 1 && pending == 0
                  ? 'all agree'
                  : '${groups.length} distinct result${groups.length == 1 ? '' : 's'}',
              accent: true,
              trailing: Text(
                pending > 0 ? '$pending running' : '${_stopwatch.elapsedMilliseconds} ms',
                style: SlashTheme.mono(size: 11.5, color: p.textFaint),
              ),
            ),
            for (final (i, g) in groups.indexed)
              _Group(
                hits: g,
                outlier: groups.length > 1 && i > 0 && g.length == 1,
                majority: i == 0 || groups.isEmpty ? null : groups.first.first,
              ),
          ],
        ],
      ),
    );
  }
}

class _Group extends StatefulWidget {
  const _Group({required this.hits, required this.outlier, this.majority});

  final List<FleetHit> hits;
  final bool outlier;

  /// The largest group's representative, to diff against.
  final FleetHit? majority;

  @override
  State<_Group> createState() => _GroupState();
}

String _textOf(FleetHit h) {
  final r = h.result;
  return h.error ?? [r!.stdout.trimRight(), r.stderr.trimRight()].where((s) => s.isNotEmpty).join('\n');
}

class _GroupState extends State<_Group> {
  late bool _diff = widget.majority != null;

  @override
  Widget build(BuildContext context) {
    final hits = widget.hits;
    final outlier = widget.outlier;
    final majority = widget.majority;
    final canDiff = majority != null && majority.error == null && hits.first.error == null;
    final p = context.palette;
    final first = hits.first;
    final r = first.result;
    final failed = first.error != null || (r != null && r.exitCode != 0);
    final text = _textOf(first);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: outlier ? p.warning : (failed ? p.danger.withValues(alpha: 0.6) : p.border)),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('×${hits.length}', style: SlashTheme.mono(size: 12, color: p.accent)),
                if (outlier) const Pill('outlier', tone: Tone.warning),
                if (failed) Pill(first.error != null ? 'unreachable' : 'exit ${r!.exitCode}', tone: Tone.danger),
                for (final h in hits)
                  Text(h.server.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                if (canDiff)
                  InkWell(
                    onTap: () => setState(() => _diff = !_diff),
                    child: Text(
                      _diff ? 'show output' : 'diff vs ${majority.server.name}',
                      style: SlashTheme.mono(size: 11.5, color: p.accent),
                    ),
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: p.border),
          if (canDiff && _diff)
            DiffView.compare(before: _textOf(majority), after: text, context: 2)
          else
            Padding(
              padding: const EdgeInsets.all(14),
              child: SelectableText(
                text.isEmpty ? '(no output)' : (text.length > 4000 ? '${text.substring(0, 4000)}\n…' : text),
                style: SlashTheme.mono(size: 12, color: text.isEmpty ? p.textFaint : p.text, height: 1.45),
              ),
            ),
        ],
      ),
    );
  }
}
