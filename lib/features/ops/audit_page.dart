import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/audit.dart';
import '../shell/page_scaffold.dart';

/// Every command Slash ran on your servers: who (you, an agent, a runbook),
/// where, when, and how it ended.
class AuditPage extends ConsumerStatefulWidget {
  const AuditPage({super.key, this.serverId});

  final String? serverId;

  @override
  ConsumerState<AuditPage> createState() => _AuditPageState();
}

class _AuditPageState extends ConsumerState<AuditPage> {
  AuditSource? _source;
  bool _failedOnly = false;
  final _query = TextEditingController();

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final all = ref.watch(auditLogProvider);
    final q = _query.text.trim().toLowerCase();
    final entries = all.where((e) {
      if (widget.serverId != null && e.serverId != widget.serverId) return false;
      if (_source != null && e.source != _source) return false;
      if (_failedOnly && !e.failed) return false;
      if (q.isNotEmpty && !e.command.toLowerCase().contains(q) && !e.serverName.toLowerCase().contains(q)) return false;
      return true;
    }).toList();
    final scoped = widget.serverId == null ? all : all.where((e) => e.serverId == widget.serverId).toList();
    final pad = context.isCompact ? Space.md : Space.lg;
    return PageScaffold(
      title: 'Audit log',
      subtitle: '${scoped.length} command${scoped.length == 1 ? '' : 's'}${widget.serverId == null || scoped.isEmpty ? '' : ' on ${scoped.first.serverName}'}',
      showBack: true,
      actions: [
        IconButton(
          tooltip: 'Copy as text',
          onPressed: entries.isEmpty
              ? null
              : () {
                  Clipboard.setData(ClipboardData(text: entries.map((e) => e.toLine()).join('\n')));
                  showToast(context, 'Copied ${entries.length} entries', tone: Tone.success);
                },
          icon: const Icon(Icons.copy_all_rounded),
        ),
      ],
      body: ListView(
        padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
        children: [
          TextField(
            controller: _query,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(hintText: 'Search commands', prefixIcon: Icon(Icons.search_rounded), isDense: true),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              FilterChip(label: const Text('failed'), selected: _failedOnly, onSelected: (v) => setState(() => _failedOnly = v)),
              for (final s in AuditSource.values)
                if (scoped.any((e) => e.source == s))
                  ChoiceChip(label: Text(s.label), selected: _source == s, onSelected: (v) => setState(() => _source = v ? s : null)),
            ],
          ),
          const SizedBox(height: Space.md),
          if (entries.isEmpty)
            const EmptyState(
              icon: Icons.receipt_long_outlined,
              title: 'Nothing recorded',
              message: 'Commands run by you, agents, runbooks and fleet runs show up here, newest first.',
            )
          else
            DecoratedBox(
              decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
              child: Column(
                children: [
                  for (final (i, e) in entries.take(400).indexed) ...[
                    if (i > 0) Divider(height: 1, color: p.border),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                e.exitCode == null ? '·' : (e.failed ? '✕' : '✓'),
                                style: SlashTheme.mono(size: 12, color: e.exitCode == null ? p.textFaint : (e.failed ? p.danger : p.success)),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  [
                                    e.serverName,
                                    e.source.label,
                                    if (e.exitCode != null && e.failed) 'exit ${e.exitCode}',
                                    if (e.elapsedMs != null) formatDuration(Duration(milliseconds: e.elapsedMs!)),
                                  ].join(' · '),
                                  style: SlashTheme.mono(size: 11, color: p.textFaint),
                                ),
                              ),
                              Text(timeAgo(e.at), style: SlashTheme.mono(size: 11, color: p.textFaint)),
                            ],
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            e.command,
                            // Without minLines it reserves all six lines.
                            minLines: 1,
                            maxLines: 6,
                            style: SlashTheme.mono(size: 12, color: p.text, height: 1.4),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}
