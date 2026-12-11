import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/alerts/alert_models.dart';
import '../../ops/alerts/alerts_state.dart';
import '../../ops/alerts/uptime.dart';
import '../../ops/ops_state.dart';
import '../shell/page_scaffold.dart';

/// A status page for what you monitor: 90 days of checks per target,
/// uptime over standard windows, response times and past outages.
class UptimePage extends ConsumerWidget {
  const UptimePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final series = ref.watch(uptimeProvider);
    final rules = {for (final r in ref.watch(alertRulesProvider)) r.id: r};
    final servers = {for (final s in ref.watch(serversProvider)) s.id: s.name};
    final incidents = ref.watch(incidentsProvider);
    final rows = <_Row>[];
    for (final s in series.values) {
      final i = s.key.indexOf(':');
      final serverId = s.key.substring(0, i);
      final rule = rules[s.key.substring(i + 1)];
      if (rule == null) continue;
      rows.add(_Row(
        series: s,
        rule: rule,
        where: serverId == 'phone' ? 'from this phone' : servers[serverId] ?? serverId,
        outages: incidents.where((x) => incidentKey(x.ruleId, x.serverId) == s.key).toList(),
      ));
    }
    rows.sort((a, b) => (a.series.uptime(30) ?? 2).compareTo(b.series.uptime(30) ?? 2));
    final pad = context.isCompact ? Space.md : Space.lg;
    final overall = _overall(rows);
    return PageScaffold(
      title: 'Uptime',
      subtitle: overall == null ? 'No checks yet' : '${_pct(overall)} over 30 days',
      showBack: true,
      actions: [
        IconButton(
          tooltip: 'Copy status report',
          onPressed: rows.isEmpty
              ? null
              : () {
                  Clipboard.setData(ClipboardData(text: _report(rows)));
                  showToast(context, 'Status report copied', tone: Tone.success);
                },
          icon: const Icon(Icons.ios_share_rounded),
        ),
      ],
      body: rows.isEmpty
          ? EmptyState(
              icon: Icons.monitor_heart_outlined,
              title: 'Nothing measured yet',
              message: 'Endpoint, TCP, service, container and reachability alerts record every check here, building a 90-day history.',
              action: OutlinedButton.icon(
                onPressed: () => context.go(Routes.alerts),
                icon: const Icon(Icons.add_alert_outlined, size: 18),
                label: const Text('Add a check'),
              ),
            )
          : ListView(
              padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
              children: [
                Text(
                  'Each bar is a day. Green means every check passed; a lighter tint means a few failed; red means it was down for a real part of the day.',
                  style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.45),
                ),
                const SizedBox(height: Space.md),
                for (final r in rows) _Target(row: r),
              ],
            ),
    );
  }
}

class _Row {
  const _Row({required this.series, required this.rule, required this.where, required this.outages});

  final UptimeSeries series;
  final AlertRule rule;
  final String where;
  final List<Incident> outages;
}

double? _overall(List<_Row> rows) {
  final v = rows.map((r) => r.series.uptime(30)).nonNulls.toList();
  return v.isEmpty ? null : v.reduce((a, b) => a + b) / v.length;
}

String _pct(double v) {
  if (v >= 1) return '100%';
  final s = (v * 100).toStringAsFixed(v >= 0.99 ? 3 : 2);
  return '${s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '')}%';
}

/// Downtime one uptime ratio allows over [days], e.g. 99.9% → 43m a month.
String _budget(double target, int days) => formatDuration(Duration(minutes: ((1 - target) * days * 24 * 60).round()));

String _report(List<_Row> rows) {
  final b = StringBuffer('Status (${DateTime.now().toLocal().toString().substring(0, 16)})\n');
  for (final r in rows) {
    final u = [for (final n in [1, 7, 30, 90]) '${n}d ${r.series.uptime(n) == null ? '–' : _pct(r.series.uptime(n)!)}'].join(' · ');
    b.writeln('- ${r.rule.title} (${r.where}): $u');
  }
  return b.toString();
}

class _Target extends StatelessWidget {
  const _Target({required this.row});

  final _Row row;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final s = row.series;
    final window = s.window(90);
    final down = row.outages.where((o) => o.active).isNotEmpty;
    final avg = window.nonNulls.map((d) => d.latencyAvg).nonNulls.toList();
    final latency = avg.isEmpty ? null : avg.reduce((a, b) => a + b) / avg.length;
    final past = row.outages.where((o) => !o.active).take(3).toList();
    return Container(
      margin: const EdgeInsets.only(bottom: Space.md),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        border: Border.all(color: down ? p.danger : p.border),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              StatusDot(tone: down ? Tone.danger : Tone.success, pulse: down),
              const SizedBox(width: 8),
              Expanded(
                child: Text(row.rule.title, style: const TextStyle(fontWeight: FontWeight.w600), maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              Text(s.uptime(30) == null ? '–' : _pct(s.uptime(30)!), style: SlashTheme.mono(size: 13, color: down ? p.danger : p.text)),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 18, top: 2),
            child: Text(
              [row.where, if (latency != null) 'avg ${latency.round()}ms', if (s.p95 != null) 'p95 ${s.p95!.round()}ms'].join(' · '),
              style: SlashTheme.mono(size: 11, color: p.textFaint),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(height: 28, child: _Bars(days: window)),
          const SizedBox(height: 6),
          Row(
            children: [
              Text('90 days ago', style: SlashTheme.mono(size: 10, color: p.textFaint)),
              const Spacer(),
              Text('today', style: SlashTheme.mono(size: 10, color: p.textFaint)),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              for (final n in const [1, 7, 30, 90])
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(n == 1 ? '24h' : '${n}d', style: SlashTheme.label(p, color: p.textFaint)),
                      Text(s.uptime(n) == null ? '–' : _pct(s.uptime(n)!), style: SlashTheme.mono(size: 12.5, color: p.text)),
                    ],
                  ),
                ),
            ],
          ),
          if (s.recent.length > 2) ...[
            const SizedBox(height: 10),
            SizedBox(height: 30, child: Sparkline(values: s.recent, height: 30, color: p.accent)),
          ],
          if (past.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final o in past)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(
                  '${slashClockOf(o.firedAt)}  down ${formatDuration(o.resolvedAt!.difference(o.firedAt))}${o.detail.isEmpty ? '' : ' · ${o.detail}'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: SlashTheme.mono(size: 11, color: p.textMuted),
                ),
              ),
          ],
          const SizedBox(height: 8),
          Text(
            '99.9% allows ${_budget(0.999, 30)} down a month; 99.99% allows ${_budget(0.9999, 30)}.',
            style: TextStyle(color: p.textFaint, fontSize: 11.5),
          ),
        ],
      ),
    );
  }
}

String slashClockOf(DateTime t) {
  final l = t.toLocal();
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  String two(int v) => v.toString().padLeft(2, '0');
  return '${l.day} ${months[l.month - 1]} ${two(l.hour)}:${two(l.minute)}';
}

class _Bars extends StatelessWidget {
  const _Bars({required this.days});

  final List<UptimeDay?> days;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Color colorOf(UptimeDay? d) {
      final r = d?.ratio;
      if (r == null) return p.raised;
      if (r >= 1) return p.success;
      if (r >= 0.99) return Color.lerp(p.success, p.warning, 0.55)!;
      if (r >= 0.95) return p.warning;
      return p.danger;
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, d) in days.indexed) ...[
          if (i > 0) const SizedBox(width: 1.5),
          Expanded(
            child: Tooltip(
              message: d == null ? 'no data' : '${_pct(d.ratio!)} · ${d.total} checks',
              child: DecoratedBox(
                decoration: BoxDecoration(color: colorOf(d), borderRadius: const BorderRadius.all(Radius.circular(1.5))),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
