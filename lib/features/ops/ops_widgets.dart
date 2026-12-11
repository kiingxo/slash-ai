import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ops/audit.dart';
import '../../core/storage/prefs.dart';
import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import 'ops_logic.dart';

/// Shown instead of any ops screen on the web build.
class SshUnavailable extends StatelessWidget {
  const SshUnavailable({super.key});

  @override
  Widget build(BuildContext context) => const EmptyState(
    icon: Icons.desktop_access_disabled_rounded,
    title: 'Servers need the app',
    message:
        'Slash talks to your servers over SSH, and browsers cannot open raw network '
        'sockets. Install Slash on your phone, tablet or desktop to monitor servers, '
        'open a terminal, tail logs and run runbooks.',
  );
}

/// Live status of one server, derived from its telemetry.
({Tone tone, String label, bool pulse}) telemetryStatus(ServerTelemetry t) {
  final snap = t.snapshot;
  if (t.error != null) return (tone: Tone.danger, label: 'Offline', pulse: false);
  if (snap == null || t.stale) return (tone: Tone.neutral, label: 'Connecting…', pulse: true);
  final n = snap.alerts.length;
  if (n > 0) return (tone: Tone.warning, label: n == 1 ? '1 alert' : '$n alerts', pulse: true);
  return (tone: Tone.success, label: 'Healthy', pulse: false);
}

Color percentColor(SlashPalette p, double v, {double warn = 75, double danger = 90}) =>
    v >= danger ? p.danger : (v >= warn ? p.warning : p.accent);

/// Scrollable, padded body for a sheet whose content can grow past the screen.
class SheetBody extends StatelessWidget {
  const SheetBody({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xl),
    child: child,
  );
}

/// Presents [child] as a bottom sheet on phones and a dialog on wide screens.
Future<T?> showOpsSheet<T>(
  BuildContext context, {
  required String title,
  required Widget Function(BuildContext context) builder,
  bool dismissible = true,
}) {
  final p = context.palette;
  Widget frame(BuildContext ctx, {required bool sheet}) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      // On phones the theme's sheet drag handle sits above this row.
      Padding(
        padding: EdgeInsets.fromLTRB(Space.lg, sheet ? 0 : Space.md, Space.sm, 0),
        child: Row(
          children: [
            Expanded(
              child: Text(title, style: ctx.text.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            ),
            IconButton(
              tooltip: 'Close',
              onPressed: () => Navigator.maybePop(ctx),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
      ),
      Flexible(child: builder(ctx)),
    ],
  );

  if (context.isCompact) {
    return showModalBottomSheet<T>(
      context: context,
      // Above the bottom navigation bar, not under it.
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      isDismissible: dismissible,
      enableDrag: dismissible,
      backgroundColor: p.surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radii.xl)),
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.92),
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
          child: frame(ctx, sheet: true),
        ),
      ),
    );
  }
  return showDialog<T>(
    context: context,
    barrierDismissible: dismissible,
    builder: (ctx) => Dialog(
      backgroundColor: p.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.xl),
        side: BorderSide(color: p.border),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 620, maxHeight: MediaQuery.sizeOf(ctx).height * 0.88),
        child: frame(ctx, sheet: false),
      ),
    ),
  );
}

/// Confirms, runs [command] on [server], reports the outcome and refreshes
/// telemetry. Returns the result, or null when cancelled or it failed to run.
Future<CommandResult?> runConfirmed(
  BuildContext context,
  WidgetRef ref, {
  required ServerProfile server,
  required String title,
  required String Function() command,
  String confirmLabel = 'Run',
  bool destructive = false,
  String? note,
  Duration timeout = const Duration(minutes: 2),
}) async {
  final String cmd;
  try {
    cmd = command();
  } catch (e) {
    showToast(context, '$e', tone: Tone.danger);
    return null;
  }
  final ok = await confirm(
    context,
    title: title,
    message:
        'This runs on ${server.name} (${server.endpoint}):\n\n${describeCommands([cmd])}'
        '${note == null ? '' : '\n\n$note'}',
    confirmLabel: confirmLabel,
    destructive: destructive,
  );
  if (!ok || !context.mounted) return null;
  showToast(context, 'Running `$cmd`…');
  try {
    final conn = await ref.read(sshPoolProvider).connect(server.id);
    final result = await conn.run(cmd, timeout: timeout);
    ref.read(auditLogProvider.notifier).record(
      serverId: server.id,
      serverName: server.name,
      source: AuditSource.action,
      command: cmd,
      exitCode: result.exitCode,
      elapsed: result.elapsed,
    );
    if (context.mounted) {
      if (result.ok) {
        showToast(context, 'Done: $cmd', tone: Tone.success);
      } else {
        final detail = result.stderr.trim().isEmpty ? result.stdout.trim() : result.stderr.trim();
        final sudoHint = detail.contains('password is required')
            ? ' — passwordless sudo is not set up for this user.'
            : '';
        showToast(context, 'Exit ${result.exitCode}: ${_firstLine(detail)}$sudoHint', tone: Tone.danger);
      }
    }
    unawaited(ref.read(telemetryProvider(server.id).notifier).refresh());
    return result;
  } catch (e) {
    if (context.mounted) showToast(context, '$e', tone: Tone.danger);
    return null;
  }
}

String _firstLine(String s) {
  final line = s.split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => '');
  return line.length > 160 ? '${line.substring(0, 160)}…' : line;
}

/// Compact metric: label, value, bar and optional sparkline.
class MetricTile extends StatelessWidget {
  const MetricTile({super.key, required this.label, required this.percent, this.history = const [], this.detail});

  final String label;
  final double? percent;
  final List<double> history;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final v = percent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(fontSize: 11, color: p.textFaint, fontWeight: FontWeight.w600, letterSpacing: 0.6),
            ),
            const Spacer(),
            Text(
              v == null ? '—' : '${v.round()}%',
              style: SlashTheme.mono(size: 12, color: v == null ? p.textFaint : p.text, weight: FontWeight.w600),
            ),
          ],
        ),
        const SizedBox(height: 4),
        UsageBar(percent: v ?? 0, height: 4),
        if (history.length > 1) ...[
          const SizedBox(height: 6),
          Sparkline(values: history, height: 22, max: 100, color: percentColor(p, v ?? 0)),
        ],
        if (detail != null) ...[
          const SizedBox(height: 2),
          Text(
            detail!,
            style: TextStyle(fontSize: 11, color: p.textFaint),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );
  }
}

/// Monospace output with exit status, copy and a scroll cap.
class CommandOutput extends StatelessWidget {
  const CommandOutput({super.key, required this.result, this.maxHeight = 320});

  final CommandResult result;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Pill(
              result.exitCode == null ? 'no exit code' : 'exit ${result.exitCode}',
              tone: result.ok ? Tone.success : Tone.danger,
              icon: result.ok ? Icons.check_rounded : Icons.close_rounded,
            ),
            const SizedBox(width: Space.sm),
            Text(_elapsed(result.elapsed), style: SlashTheme.mono(size: 11, color: p.textFaint)),
          ],
        ),
        const SizedBox(height: Space.sm),
        CodeBlock(code: result.combined, maxHeight: maxHeight, label: result.command),
      ],
    );
  }

  static String _elapsed(Duration d) =>
      d.inMilliseconds < 1000 ? '${d.inMilliseconds} ms' : '${(d.inMilliseconds / 1000).toStringAsFixed(1)} s';
}

/// Recently run ad-hoc commands (most recent first), shared across servers.
class RecentCommands extends Notifier<List<String>> {
  static const key = 'ops.recentCommands';
  static const max = 15;

  @override
  List<String> build() {
    final raw = ref.read(prefsProvider).json(key);
    return raw is List ? [for (final c in raw) '$c'] : const [];
  }

  Future<void> add(String command) async {
    state = [command, ...state.where((c) => c != command)].take(max).toList();
    await ref.read(prefsProvider).setJson(key, state);
  }

  Future<void> remove(String command) async {
    state = state.where((c) => c != command).toList();
    await ref.read(prefsProvider).setJson(key, state);
  }
}

final recentCommandsProvider = NotifierProvider<RecentCommands, List<String>>(RecentCommands.new);
