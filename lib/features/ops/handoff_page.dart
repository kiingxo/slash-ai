import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../ops/alerts/alerts_state.dart';
import '../../ops/alerts/uptime.dart';
import '../../ops/audit.dart';
import '../../ops/handoff.dart';
import '../../ops/ops_state.dart';
import '../shell/page_scaffold.dart';

/// What the next person on call needs: open incidents, time to resolve,
/// uptime and every change made during the shift.
class HandoffPage extends ConsumerStatefulWidget {
  const HandoffPage({super.key});

  @override
  ConsumerState<HandoffPage> createState() => _HandoffPageState();
}

class _HandoffPageState extends ConsumerState<HandoffPage> {
  Duration _window = const Duration(hours: 12);

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final now = DateTime.now();
    final since = now.subtract(_window);
    final stats = shiftStats(
      incidents: ref.watch(incidentsProvider),
      audit: ref.watch(auditLogProvider),
      since: since,
      now: now,
    );
    final rules = {for (final r in ref.watch(alertRulesProvider)) r.id: r};
    final servers = {for (final s in ref.watch(serversProvider)) s.id: s.name};
    String nameOf(String key) {
      final i = key.indexOf(':');
      final server = key.substring(0, i);
      final rule = rules[key.substring(i + 1)]?.title ?? key.substring(i + 1);
      return server == 'phone' ? rule : '${servers[server] ?? server} · $rule';
    }

    final report = shiftReport(stats: stats, uptime: ref.watch(uptimeProvider), nameOf: nameOf, since: since, now: now);
    final pad = context.isCompact ? Space.md : Space.lg;
    return PageScaffold(
      title: 'Handoff',
      subtitle: stats.open.isEmpty ? 'All clear' : '${stats.open.length} open',
      showBack: true,
      actions: [
        IconButton(
          tooltip: 'Copy as Markdown',
          onPressed: () {
            Clipboard.setData(ClipboardData(text: report));
            showToast(context, 'Handoff copied — paste it into Slack or Teams', tone: Tone.success);
          },
          icon: const Icon(Icons.copy_rounded),
        ),
      ],
      body: ListView(
        padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
        children: [
          Wrap(
            spacing: 6,
            children: [
              for (final (label, d) in const [
                ('8h', Duration(hours: 8)),
                ('12h', Duration(hours: 12)),
                ('24h', Duration(hours: 24)),
                ('7d', Duration(days: 7)),
              ])
                ChoiceChip(label: Text(label), selected: _window == d, onSelected: (_) => setState(() => _window = d)),
            ],
          ),
          const SizedBox(height: Space.md),
          Row(
            children: [
              _Stat(label: 'open', value: '${stats.open.length}', tone: stats.open.isEmpty ? null : Tone.danger),
              _Stat(label: 'opened', value: '${stats.opened.length}'),
              _Stat(label: 'mttr', value: stats.mttr == null ? '–' : _short(stats.mttr!)),
              _Stat(label: 'changes', value: '${stats.changes.length}'),
            ],
          ),
          const SizedBox(height: Space.md),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              border: Border.all(color: p.border),
              borderRadius: const BorderRadius.all(Radii.lg),
            ),
            child: MarkdownView(report),
          ),
        ],
      ),
    );
  }
}

String _short(Duration d) =>
    d.inHours >= 1 ? '${d.inHours}h${d.inMinutes % 60}m' : (d.inMinutes >= 1 ? '${d.inMinutes}m' : '${d.inSeconds}s');

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value, this.tone});

  final String label;
  final String value;
  final Tone? tone;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value, style: SlashTheme.mono(size: 22, color: tone == Tone.danger ? p.danger : p.text)),
          Text(label, style: SlashTheme.label(p, color: p.textFaint)),
        ],
      ),
    );
  }
}
