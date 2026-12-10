import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../ai/agent/prompts.dart';
import '../../ai/ai_settings.dart';
import '../../core/storage/prefs.dart';
import '../../ops/alerts/alert_models.dart';
import '../../ops/alerts/alerts_state.dart';
import 'agent_state.dart';

/// Whether new incidents are investigated by an agent automatically.
class AutopilotEnabled extends Notifier<bool> {
  static const _key = 'autopilot.enabled';

  @override
  bool build() => ref.read(prefsProvider).flag(_key) ?? true;

  void set(bool on) {
    state = on;
    ref.read(prefsProvider).setFlag(_key, on);
  }
}

final autopilotEnabledProvider = NotifierProvider<AutopilotEnabled, bool>(AutopilotEnabled.new);

/// incident id → agent session that investigated it.
class IncidentSessions extends Notifier<Map<String, String>> {
  static const _key = 'autopilot.sessions';

  @override
  Map<String, String> build() {
    final raw = ref.read(prefsProvider).json(_key);
    return {
      if (raw is Map)
        for (final MapEntry(:key, :value) in raw.entries) '$key': '$value',
    };
  }

  void link(String incidentId, String sessionId) {
    final next = {...state, incidentId: sessionId};
    // Keep the newest 100.
    final keys = next.keys.toList();
    for (final k in keys.take((keys.length - 100).clamp(0, keys.length))) {
      next.remove(k);
    }
    state = next;
    ref.read(prefsProvider).setJson(_key, next);
  }
}

final incidentSessionsProvider = NotifierProvider<IncidentSessions, Map<String, String>>(IncidentSessions.new);

/// The investigation prompt for an incident.
String investigationPrompt(Incident i) => '''
Incident on ${i.serverName.isEmpty ? 'this server' : i.serverName}: ${i.title}
${i.value.isEmpty ? '' : 'Value: ${i.value}\n'}${i.detail.isEmpty ? '' : 'Detail: ${i.detail}\n'}Fired at ${i.firedAt.toIso8601String()} (severity ${i.severity.name}).

Investigate now, read-only. Gather evidence (status, recent logs around the
firing time, resource usage, recent deploys, config changes, related
services), then answer in this shape:

**Cause** — one or two sentences, with the evidence (log lines, numbers).
**Fix** — the exact commands or file edits you would make, smallest
reversible change first, and how to roll back.
**Verify** — how to confirm it worked.
**Prevent** — one line, if there is something worth changing.

If you learn something durable about this server, save it with `remember`.
'''.trim();

/// Starts a read-only investigation for [incident]. Returns the session id.
String investigate(Ref ref, Incident incident) => _investigate(ref.read, incident);

/// [investigate] for widgets.
String investigateFromWidget(WidgetRef ref, Incident incident) => _investigate(ref.read, incident);

/// [applyFix] for widgets.
void applyFixFromWidget(WidgetRef ref, String sessionId) => _applyFix(ref.read, sessionId);

typedef _Read = T Function<T>(ProviderListenable<T> provider);

String _investigate(_Read read, Incident incident) {
  final existing = read(incidentSessionsProvider)[incident.id];
  if (existing != null) return existing;
  final session = read(agentSessionsProvider.notifier).create(
    mode: AgentMode.ask,
    title: 'Incident · ${incident.title}',
    target: incident.serverId == null ? null : 'server:${incident.serverId}',
  );
  read(incidentSessionsProvider.notifier).link(incident.id, session.id);
  unawaited(read(agentProvider(session.id).notifier).send(investigationPrompt(incident)));
  return session.id;
}

/// Hands an investigated incident to Ops mode to apply the proposed fix.
void applyFix(Ref ref, String sessionId) => _applyFix(ref.read, sessionId);

void _applyFix(_Read read, String sessionId) {
  final controller = read(agentProvider(sessionId).notifier)..setMode(AgentMode.ops);
  unawaited(controller.send(
    'Apply the fix you proposed. Validate before reloading, prefer reload over restart, '
    'verify the service is healthy afterwards, and tell me how to roll back.',
  ));
}

/// Watches incidents and investigates new ones while the app is open.
/// Read by the app shell so it lives as long as the app.
final incidentAutopilotProvider = Provider<void>((ref) {
  ref.listen<List<Incident>>(activeIncidentsProvider, (prev, next) {
    if (!ref.read(autopilotEnabledProvider) || ref.read(llmProvider) == null) return;
    final seen = {for (final i in prev ?? const <Incident>[]) i.id};
    final linked = ref.read(incidentSessionsProvider);
    for (final i in next) {
      if (seen.contains(i.id) || linked.containsKey(i.id) || !i.active || i.serverId == null) continue;
      // Only fresh incidents; old ones restored from storage aren't news.
      if (DateTime.now().difference(i.firedAt) > const Duration(minutes: 15)) continue;
      investigate(ref, i);
    }
  });
});

/// The postmortem prompt: blameless, evidence first, built from the incident,
/// the investigation (when there is one) and the server's own timeline.
String postmortemPrompt(Incident i, {String? investigation}) {
  final dur = (i.resolvedAt ?? DateTime.now()).difference(i.firedAt);
  return '''
Write a blameless postmortem for this incident on ${i.serverName.isEmpty ? 'the server' : i.serverName}.

Incident: ${i.title}
Severity: ${i.severity.name}
Fired: ${i.firedAt.toIso8601String()}
${i.resolvedAt == null ? 'Status: still open' : 'Resolved: ${i.resolvedAt!.toIso8601String()} (after ${dur.inMinutes} min)'}
${i.value.isEmpty ? '' : 'Value: ${i.value}\n'}${i.detail.isEmpty ? '' : 'Detail: ${i.detail}\n'}${investigation == null ? '' : '\nWhat the investigation found:\n$investigation\n'}
Read-only. First gather facts: use `server_timeline` around the window
(changes in the hours before it fired), `log_patterns` on the affected
service, and `server_metrics` with history if available. Never guess a
timestamp; cite where each fact came from.

Then write it in Markdown with exactly these sections:
# <one-line title>
**Summary** · 2–3 sentences.
**Impact** · who/what was affected, for how long.
**Timeline** · a table: time | event | source.
**Root cause** · the chain of causes, not just the trigger.
**Resolution** · what fixed it (or what is still needed).
**What went well / what didn't**
**Action items** · a table: action | type (prevent/detect/mitigate) | priority.
'''.trim();
}

/// Starts a postmortem session for [incident]. Returns the session id.
String writePostmortemFromWidget(WidgetRef ref, Incident incident) {
  final linked = ref.read(incidentSessionsProvider)[incident.id];
  String? findings;
  if (linked != null) {
    final s = ref.read(agentSessionsProvider).where((s) => s.id == linked).firstOrNull;
    final text = s?.preview;
    if (text != null && text.isNotEmpty) findings = text.length > 6000 ? text.substring(0, 6000) : text;
  }
  final session = ref.read(agentSessionsProvider.notifier).create(
    mode: AgentMode.ask,
    title: 'Postmortem · ${incident.title}',
    target: incident.serverId == null ? null : 'server:${incident.serverId}',
  );
  unawaited(ref.read(agentProvider(session.id).notifier).send(postmortemPrompt(incident, investigation: findings)));
  return session.id;
}
