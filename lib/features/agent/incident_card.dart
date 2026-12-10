import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/alerts/alert_models.dart';
import 'agent_state.dart';
import 'autopilot.dart';

Tone severityTone(Severity s) => switch (s) {
  Severity.critical => Tone.danger,
  Severity.warning => Tone.warning,
  _ => Tone.info,
};

/// An incident with what the autopilot found and the next action.
class IncidentCard extends ConsumerWidget {
  const IncidentCard({super.key, required this.incident});

  final Incident incident;

  /// Pulls the "Cause" paragraph out of the investigation answer.
  static String? _cause(String text) {
    final m = RegExp(r'\*\*Cause\*\*\s*[—:-]?\s*(.+?)(?:\n\s*\n|\n\*\*|$)', dotAll: true).firstMatch(text);
    final raw = (m?.group(1) ?? text).trim();
    if (raw.isEmpty) return null;
    final flat = raw.replaceAll(RegExp(r'[`*_#>]'), '').replaceAll('\n', ' ');
    return flat.length > 220 ? '${flat.substring(0, 219)}…' : flat;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final sessionId = ref.watch(incidentSessionsProvider.select((m) => m[incident.id]));
    final session = sessionId == null ? null : ref.watch(agentSessionsProvider.select((l) => l.where((s) => s.id == sessionId).firstOrNull));
    final running = sessionId != null && ref.watch(agentProvider(sessionId).select((r) => r.running));
    final cause = session == null || running ? null : _cause(session.preview);
    final tone = severityTone(incident.severity);

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.surface,
          border: Border.all(color: incident.severity == Severity.critical ? p.danger.withValues(alpha: 0.7) : p.border),
          borderRadius: const BorderRadius.all(Radii.lg),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Pill(incident.severity.name, tone: tone, solid: incident.severity == Severity.critical),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    [if (incident.serverName.isNotEmpty) incident.serverName, if (incident.value.isNotEmpty) incident.value, timeAgo(incident.firedAt)].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SlashTheme.mono(size: 11.5, color: p.textFaint, height: 1.2),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(incident.title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15.5, height: 1.3)),
            const SizedBox(height: 10),
            if (running)
              Row(
                children: [
                  const StatusDot(tone: Tone.accent, pulse: true),
                  const SizedBox(width: 6),
                  Text('autopilot investigating…', style: SlashTheme.mono(size: 12, color: p.accent)),
                ],
              )
            else if (cause != null)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: p.canvas,
                  border: Border.all(color: p.border),
                  borderRadius: const BorderRadius.all(Radii.sm),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('/ LIKELY CAUSE', style: SlashTheme.label(p, size: 10, color: p.accent)),
                    const SizedBox(height: 4),
                    Text(cause, style: TextStyle(color: p.text, fontSize: 13.5, height: 1.45)),
                  ],
                ),
              )
            else if (incident.detail.isNotEmpty)
              Text(incident.detail, maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.textMuted, fontSize: 13)),
            const SizedBox(height: 12),
            Row(
              children: [
                if (sessionId == null)
                  Expanded(
                    child: FilledButton(
                      onPressed: incident.serverId == null
                          ? null
                          : () => context.go(Routes.agentSession(investigateFromWidget(ref, incident))),
                      child: const Text('Investigate'),
                    ),
                  )
                else if (!running && cause != null)
                  Expanded(
                    child: FilledButton(
                      onPressed: () {
                        applyFixFromWidget(ref, sessionId);
                        context.go(Routes.agentSession(sessionId));
                      },
                      child: const Text('Apply fix'),
                    ),
                  )
                else
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => context.go(Routes.agentSession(sessionId)),
                      child: const Text('Watch'),
                    ),
                  ),
                const SizedBox(width: Space.sm),
                OutlinedButton(
                  onPressed: sessionId == null
                      ? () => context.go(incident.serverId == null ? Routes.ops : Routes.server(incident.serverId!))
                      : () => context.go(Routes.agentSession(sessionId)),
                  child: Text(sessionId == null ? 'Server' : 'Report'),
                ),
              ],
            ),
          ],
        ),
      ),
    ).animate().fadeIn(duration: 240.ms).slideY(begin: 0.04, end: 0, curve: Motion.curve);
  }
}
