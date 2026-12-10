import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ops/audit.dart';
import '../../ai/ai_settings.dart';
import '../../core/storage/prefs.dart';
import '../../ops/agents/cli_agents.dart';
import '../../ops/ops_state.dart';

/// Which coding agents a server has, cached per server for the session.
final cliAvailabilityProvider = FutureProvider.family<CliAvailability, String>((ref, serverId) async {
  final conn = await ref.read(sshPoolProvider).connect(serverId);
  return detectCliAgents(conn);
});

/// A delegated run (live or finished).
class DelegateRun {
  DelegateRun({
    required this.id,
    required this.serverId,
    required this.serverName,
    required this.agent,
    required this.autonomy,
    required this.cwd,
    required this.turns,
    required this.startedAt,
  });

  final String id;
  final String serverId;
  final String serverName;
  final CliAgent agent;
  final CliAutonomy autonomy;
  final String cwd;
  final DateTime startedAt;

  /// Each prompt and the events it produced, in order.
  final List<DelegateTurn> turns;
  CliRun? live;
  String? sessionId;
  double cost = 0;

  bool get running => live != null && !live!.finished;
  String get title => turns.isEmpty ? agent.label : turns.first.prompt;

  /// Last thing the agent said, for previews.
  String get lastText {
    for (final t in turns.reversed) {
      for (final e in t.events.reversed) {
        if (e is CliText && !e.thinking) return e.text;
        if (e is CliDone && (e.message ?? '').isNotEmpty) return e.message!;
      }
    }
    return '';
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'serverId': serverId,
    'serverName': serverName,
    'agent': agent.name,
    'autonomy': autonomy.name,
    'cwd': cwd,
    'startedAt': startedAt.toIso8601String(),
    'sessionId': sessionId,
    'cost': cost,
    'prompts': [for (final t in turns) t.prompt],
    'last': lastText.length > 2000 ? lastText.substring(0, 2000) : lastText,
  };

  static DelegateRun? fromJson(Object? j) {
    if (j is! Map) return null;
    final agent = CliAgent.values.where((a) => a.name == j['agent']).firstOrNull;
    if (agent == null) return null;
    final prompts = [for (final p in (j['prompts'] as List? ?? const [])) '$p'];
    final last = '${j['last'] ?? ''}';
    final run = DelegateRun(
      id: '${j['id']}',
      serverId: '${j['serverId']}',
      serverName: '${j['serverName']}',
      agent: agent,
      autonomy: CliAutonomy.values.where((a) => a.name == j['autonomy']).firstOrNull ?? CliAutonomy.readOnly,
      cwd: '${j['cwd'] ?? '~'}',
      startedAt: DateTime.tryParse('${j['startedAt']}') ?? DateTime.now(),
      turns: [
        for (final (i, p) in prompts.indexed) DelegateTurn(p, [if (i == prompts.length - 1 && last.isNotEmpty) CliText(last)]),
      ],
    )
      ..sessionId = j['sessionId'] as String?
      ..cost = (j['cost'] as num?)?.toDouble() ?? 0;
    return run;
  }
}

class DelegateTurn {
  DelegateTurn(this.prompt, [List<CliEvent>? events]) : events = events ?? [];

  final String prompt;
  final List<CliEvent> events;
}

/// System prompt appended to delegated agents so they behave like an
/// on-call engineer on a production box.
const delegateSystemPrompt = '''
You are running on a live server, driven from the Slash mobile app by an
engineer on their phone. Be careful and concise: inspect before changing,
prefer reversible changes, validate configs before reloading, never print
secrets, and finish with a short summary of what you found or changed and
how to roll it back. If slashd's MCP tools are available (timeline,
log_patterns, server_overview), use them first; they are faster and safer
than shell commands.''';

class DelegateRuns extends Notifier<List<DelegateRun>> {
  static const _key = 'delegate.runs';

  @override
  List<DelegateRun> build() {
    final raw = ref.read(prefsProvider).json(_key);
    return [
      if (raw is List)
        for (final j in raw) ?DelegateRun.fromJson(j),
    ];
  }

  void _save() {
    final keep = state.take(40).map((r) => r.toJson()).toList();
    unawaited(ref.read(prefsProvider).setJson(_key, keep));
  }

  void _touch() {
    state = [...state];
  }

  DelegateRun? byId(String id) => state.where((r) => r.id == id).firstOrNull;

  /// Starts a new delegated run; returns its id.
  Future<String> start({
    required String serverId,
    required CliAgent agent,
    required CliAutonomy autonomy,
    required String prompt,
    String cwd = '~',
    bool lendKey = false,
    String? model,
  }) async {
    final server = ref.read(serversProvider).firstWhere((s) => s.id == serverId);
    final run = DelegateRun(
      id: DateTime.now().microsecondsSinceEpoch.toRadixString(36),
      serverId: serverId,
      serverName: server.name,
      agent: agent,
      autonomy: autonomy,
      cwd: cwd,
      turns: [],
      startedAt: DateTime.now(),
    );
    state = [run, ...state];
    await _go(run, prompt, lendKey: lendKey, model: model);
    return run.id;
  }

  /// Continues a run's session with a follow-up.
  Future<void> followUp(String id, String prompt, {bool lendKey = false}) async {
    final run = byId(id);
    if (run == null || run.running) return;
    await _go(run, prompt, lendKey: lendKey, resume: run.sessionId);
  }

  void stop(String id) => byId(id)?.live?.stop();

  void remove(String id) {
    stop(id);
    state = state.where((r) => r.id != id).toList();
    _save();
  }

  Future<void> _go(DelegateRun run, String prompt, {bool lendKey = false, String? resume, String? model}) async {
    final turn = DelegateTurn(prompt);
    run.turns.add(turn);
    _touch();
    String? key;
    if (lendKey) {
      final cfg = ref.read(aiSettingsProvider).value?.configs[run.agent.providerId];
      key = cfg?.apiKey;
    }
    try {
      final conn = await ref.read(sshPoolProvider).connect(run.serverId);
      final live = await CliRun.start(
        conn,
        run.agent,
        prompt: prompt,
        autonomy: run.autonomy,
        cwd: run.cwd,
        resume: resume,
        lendKey: key,
        model: model,
        systemPrompt: resume == null ? delegateSystemPrompt : null,
      );
      run.live = live;
      ref.read(auditLogProvider.notifier).record(
        serverId: run.serverId,
        serverName: run.serverName,
        source: AuditSource.delegate,
        command: '${run.agent.binary} (${run.autonomy.label.toLowerCase()}): $prompt',
        context: run.sessionId,
      );
      _touch();
      live.stream.listen(
        (e) {
          turn.events.add(e);
          if (e is CliStarted && e.sessionId != null) run.sessionId = e.sessionId;
          if (e is CliDone) {
            if (e.sessionId != null) run.sessionId = e.sessionId;
            run.cost += e.costUsd ?? 0;
          }
          _touch();
        },
        onDone: () {
          _touch();
          _save();
        },
      );
    } on Object catch (e) {
      turn.events
        ..add(CliError('$e'))
        ..add(const CliDone(isError: true));
      _touch();
      _save();
    }
  }
}

final delegateRunsProvider = NotifierProvider<DelegateRuns, List<DelegateRun>>(DelegateRuns.new);
