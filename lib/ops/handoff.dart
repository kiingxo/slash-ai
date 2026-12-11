import '../core/util/format.dart';
import '../env/command_policy.dart';
import 'alerts/alert_models.dart';
import 'alerts/uptime.dart';
import 'audit.dart';

/// Numbers for an on-call shift.
class ShiftStats {
  const ShiftStats({
    required this.opened,
    required this.resolved,
    required this.open,
    required this.mttr,
    required this.longest,
    required this.commands,
    required this.failed,
    required this.changes,
  });

  final List<Incident> opened;
  final List<Incident> resolved;
  final List<Incident> open;

  /// Median time to resolve, over incidents resolved in the shift.
  final Duration? mttr;
  final Incident? longest;
  final int commands;
  final int failed;

  /// Commands that changed something (not read-only), newest first.
  final List<AuditEntry> changes;
}

ShiftStats shiftStats({
  required List<Incident> incidents,
  required List<AuditEntry> audit,
  required DateTime since,
  required DateTime now,
}) {
  bool inShift(DateTime t) => !t.isBefore(since) && !t.isAfter(now);
  final opened = incidents.where((i) => inShift(i.firedAt)).toList();
  final resolved = incidents.where((i) => i.resolvedAt != null && inShift(i.resolvedAt!)).toList();
  final open = incidents.where((i) => i.active).toList();
  final durations = [for (final i in resolved) i.resolvedAt!.difference(i.firedAt)]..sort();
  Duration? median;
  if (durations.isNotEmpty) {
    final m = durations.length ~/ 2;
    median = durations.length.isOdd ? durations[m] : (durations[m - 1] + durations[m]) ~/ 2;
  }
  Incident? longest;
  for (final i in resolved) {
    if (longest == null || i.resolvedAt!.difference(i.firedAt) > longest.resolvedAt!.difference(longest.firedAt)) {
      longest = i;
    }
  }
  final cmds = audit.where((e) => inShift(e.at)).toList();
  return ShiftStats(
    opened: opened,
    resolved: resolved,
    open: open,
    mttr: median,
    longest: longest,
    commands: cmds.length,
    failed: cmds.where((e) => e.failed).length,
    changes: [
      for (final e in cmds)
        if (e.source == AuditSource.delegate || classifyCommand(e.command) != CommandClass.readOnly) e,
    ],
  );
}

/// A Markdown handoff for the next person on call.
String shiftReport({
  required ShiftStats stats,
  required Map<String, UptimeSeries> uptime,
  required String Function(String key) nameOf,
  required DateTime since,
  required DateTime now,
}) {
  String when(DateTime t) => t.toLocal().toString().substring(5, 16);
  final b = StringBuffer()
    ..writeln('## On-call handoff')
    ..writeln('${when(since)} → ${when(now)} (${formatDuration(now.difference(since))})')
    ..writeln();

  final s = stats;
  b.writeln(s.open.isEmpty ? '**All clear.** No open incidents.' : '**${s.open.length} still open.** Needs an owner.');
  b.writeln();
  if (s.open.isNotEmpty) {
    b.writeln('### Open');
    for (final i in s.open) {
      b.writeln(
        '- **${i.severity.name.toUpperCase()}** ${i.serverName.isEmpty ? 'phone' : i.serverName}: ${i.title}'
        ' — open ${formatDuration(now.difference(i.firedAt))}${i.acknowledged ? ', acknowledged' : ', **not acknowledged**'}',
      );
    }
    b.writeln();
  }

  b.writeln('### Incidents');
  b.writeln('- ${s.opened.length} opened, ${s.resolved.length} resolved');
  if (s.mttr != null) b.writeln('- Median time to resolve: ${formatDuration(s.mttr!)}');
  if (s.longest != null) {
    final l = s.longest!;
    b.writeln(
      '- Longest: ${l.serverName.isEmpty ? 'phone' : l.serverName} ${l.title} (${formatDuration(l.resolvedAt!.difference(l.firedAt))})',
    );
  }
  for (final i in s.resolved.take(10)) {
    b.writeln(
      '  - ${when(i.firedAt)} ${i.serverName.isEmpty ? 'phone' : i.serverName}: ${i.title}, ${formatDuration(i.resolvedAt!.difference(i.firedAt))}',
    );
  }
  b.writeln();

  final days = (now.difference(since).inHours / 24).ceil().clamp(1, 90);
  final rows = [
    for (final e in uptime.entries)
      if (e.value.uptime(days, now: now) != null) (nameOf(e.key), e.value.uptime(days, now: now)!),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  if (rows.isNotEmpty) {
    b.writeln('### Uptime');
    for (final (name, u) in rows.take(12)) {
      b.writeln('- $name: ${(u * 100).toStringAsFixed(u >= 1 ? 0 : 2)}%');
    }
    b.writeln();
  }

  b.writeln('### Changes');
  b.writeln('- ${s.commands} command${s.commands == 1 ? '' : 's'} run, ${s.failed} failed');
  if (s.changes.isEmpty) {
    b.writeln('- Nothing changed on servers');
  } else {
    // The same command on the same server reads once, with a count.
    final groups = <String, ({AuditEntry first, int n, int failed})>{};
    for (final e in s.changes) {
      final k = '${e.serverName}\u0000${e.source.label}\u0000${e.command}';
      final g = groups[k];
      groups[k] = g == null
          ? (first: e, n: 1, failed: e.failed ? 1 : 0)
          : (first: g.first, n: g.n + 1, failed: g.failed + (e.failed ? 1 : 0));
    }
    for (final g in groups.values.take(15)) {
      final e = g.first;
      final cmd = e.command.split('\n').first;
      final times = g.n > 1 ? ' ×${g.n}' : '';
      final failed = g.failed == 0 ? '' : (g.n == 1 ? ' (failed)' : ' (${g.failed} failed)');
      b.writeln(
        '- `${e.serverName}` ${e.source.label}: `${cmd.length > 80 ? '${cmd.substring(0, 80)}…' : cmd}`$times$failed',
      );
    }
    if (groups.length > 15) b.writeln('- …and ${groups.length - 15} more in the audit log');
  }
  return b.toString();
}
