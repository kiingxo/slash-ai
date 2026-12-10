import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/agent/agent.dart';
import '../../ai/agent/prompts.dart';
import '../../ai/agent/tool.dart';
import '../../ai/agent/tools/env_tools.dart';
import '../../ai/agent/tools/github_tools.dart';
import '../../ai/agent/tools/ops_tools.dart';
import '../../ai/agent/tools/repo_tools.dart';
import '../../ai/agent/tools/slashd_tools.dart';
import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../core/storage/prefs.dart';
import '../../core/util/format.dart';
import '../../env/env_state.dart';
import '../../ai/agent/tools/kit_tools.dart';
import '../../ai/agent/tools/security_tools.dart';
import '../../env/environment.dart';
import '../../github/github_state.dart';
import '../../ops/audit.dart';
import '../../ops/parsers.dart' show shellQuote;
import '../../ops/ops_state.dart';
import '../../ops/slashd/slashd_state.dart';
import '../changes/changes_state.dart';

/// A persisted conversation with the agent.
class AgentSession {
  const AgentSession({
    required this.id,
    required this.title,
    required this.mode,
    required this.history,
    required this.createdAt,
    required this.updatedAt,
    this.repo,
    this.branch,
    this.target,
    this.usage = const Usage(),
  });

  final String id;
  final String title;
  final AgentMode mode;
  final List<Message> history;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? repo;
  final String? branch;

  /// Environment the session works in: `server:<id>` or `workspace`.
  final String? target;
  final Usage usage;

  String get preview {
    for (final m in history.reversed) {
      if (m.role == Role.assistant && m.text.isNotEmpty) return m.text;
    }
    return '';
  }

  AgentSession copyWith({
    String? title,
    AgentMode? mode,
    List<Message>? history,
    DateTime? updatedAt,
    Usage? usage,
    String? target,
  }) => AgentSession(
    id: id,
    title: title ?? this.title,
    mode: mode ?? this.mode,
    history: history ?? this.history,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    repo: repo,
    branch: branch,
    target: target ?? this.target,
    usage: usage ?? this.usage,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'mode': mode.name,
    'repo': repo,
    'branch': branch,
    'target': ?target,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'usage': {'input': usage.input, 'output': usage.output},
    // Trim big tool outputs so storage stays small; the model only needs
    // them within the run that produced them.
    'history': [for (final m in history) _compact(m).toJson()],
  };

  static Message _compact(Message m) => Message(m.role, [
    for (final b in m.blocks)
      if (b is ToolResultBlock && b.content.length > 4000)
        ToolResultBlock(
          toolUseId: b.toolUseId,
          content: '${b.content.substring(0, 4000)}\n[trimmed]',
          isError: b.isError,
        )
      else
        b,
  ]);

  factory AgentSession.fromJson(Map<String, Object?> j) {
    final usage = (j['usage'] as Map?) ?? const {};
    return AgentSession(
      id: '${j['id']}',
      title: '${j['title']}',
      mode: AgentMode.values.asNameMap()[j['mode']] ?? AgentMode.build,
      repo: j['repo'] as String?,
      branch: j['branch'] as String?,
      target: j['target'] as String?,
      createdAt: DateTime.tryParse('${j['createdAt']}') ?? DateTime.now(),
      updatedAt: DateTime.tryParse('${j['updatedAt']}') ?? DateTime.now(),
      usage: Usage(input: (usage['input'] as num?)?.toInt() ?? 0, output: (usage['output'] as num?)?.toInt() ?? 0),
      history: [
        for (final m in (j['history'] as List? ?? const []))
          if (m is Map) Message.fromJson(m.cast<String, Object?>()),
      ],
    );
  }
}

/// All sessions, newest first.
class AgentSessionsController extends Notifier<List<AgentSession>> {
  static const _max = 40;

  Prefs get _prefs => ref.read(prefsProvider);

  @override
  List<AgentSession> build() {
    final raw = _prefs.json(PrefKeys.sessions);
    final list = [
      for (final j in (raw as List? ?? const []))
        if (j is Map) AgentSession.fromJson(j.cast<String, Object?>()),
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list;
  }

  AgentSession? byId(String id) => state.where((s) => s.id == id).firstOrNull;

  AgentSession create({required AgentMode mode, String title = 'New session', String? target}) {
    final ws = ref.read(workspaceProvider);
    final now = DateTime.now();
    final session = AgentSession(
      id: newId(),
      title: title,
      mode: mode,
      history: const [],
      createdAt: now,
      updatedAt: now,
      target: target,
      repo: ws?.ref.fullName,
      branch: ws?.branch,
    );
    state = [session, ...state].take(_max).toList();
    unawaited(_persist());
    return session;
  }

  void save(AgentSession session) {
    state = [session, ...state.where((s) => s.id != session.id)];
    unawaited(_persist());
  }

  void remove(String id) {
    state = state.where((s) => s.id != id).toList();
    unawaited(_persist());
  }

  void clearAll() {
    state = const [];
    unawaited(_persist());
  }

  Future<void> _persist() => _prefs.setJson(PrefKeys.sessions, [for (final s in state) s.toJson()]);
}

final agentSessionsProvider =
    NotifierProvider<AgentSessionsController, List<AgentSession>>(AgentSessionsController.new);

/// A tool call as shown in the activity feed.
class ToolActivity {
  const ToolActivity({
    required this.id,
    required this.name,
    required this.label,
    required this.risk,
    this.output,
    this.isError = false,
    this.elapsed,
  });

  final String id;
  final String name;
  final String label;
  final ToolRisk risk;
  final String? output;
  final bool isError;
  final Duration? elapsed;

  bool get done => output != null;

  ToolActivity finish(ToolOutput o, Duration elapsed) => ToolActivity(
    id: id,
    name: name,
    label: label,
    risk: risk,
    output: o.content,
    isError: o.isError,
    elapsed: elapsed,
  );
}

class PendingApproval {
  PendingApproval(this.call, this.label);

  final ToolUseBlock call;
  final String label;
  final _completer = Completer<bool>();

  Future<bool> get decision => _completer.future;

  void resolve(bool allow) {
    if (!_completer.isCompleted) _completer.complete(allow);
  }
}

/// Live state of a run in progress.
class AgentRun {
  const AgentRun({
    this.running = false,
    this.text = '',
    this.thinking = '',
    this.tools = const {},
    this.approval,
    this.error,
  });

  final bool running;

  /// Assistant text streaming in for the current turn.
  final String text;
  final String thinking;

  /// Every tool call seen in this session so far, by id.
  final Map<String, ToolActivity> tools;
  final PendingApproval? approval;
  final String? error;

  AgentRun copyWith({
    bool? running,
    String? text,
    String? thinking,
    Map<String, ToolActivity>? tools,
    PendingApproval? approval,
    bool clearApproval = false,
    String? error,
    bool clearError = false,
  }) => AgentRun(
    running: running ?? this.running,
    text: text ?? this.text,
    thinking: thinking ?? this.thinking,
    tools: tools ?? this.tools,
    approval: clearApproval ? null : (approval ?? this.approval),
    error: clearError ? null : (error ?? this.error),
  );
}

/// Drives one session: builds the toolset for its mode and runs the agent.
class AgentController extends Notifier<AgentRun> {
  AgentController(this.sessionId);

  final String sessionId;
  Agent? _agent;

  AgentSession? get session => ref.read(agentSessionsProvider.notifier).byId(sessionId);

  @override
  AgentRun build() {
    ref.onDispose(() => _agent?.cancel());
    // Rebuild the activity map from history so past tool calls render.
    final tools = <String, ToolActivity>{};
    for (final m in session?.history ?? const <Message>[]) {
      for (final b in m.blocks) {
        if (b is ToolUseBlock) {
          tools[b.id] = ToolActivity(id: b.id, name: b.name, label: _labelFor(b), risk: ToolRisk.read);
        } else if (b is ToolResultBlock && tools[b.toolUseId] != null) {
          tools[b.toolUseId] = tools[b.toolUseId]!.finish(ToolOutput(b.content, isError: b.isError), Duration.zero);
        }
      }
    }
    return AgentRun(tools: tools);
  }

  String _labelFor(ToolUseBlock b) {
    final path = b.input['path'] ?? b.input['glob'] ?? b.input['pattern'] ?? b.input['command'] ?? b.input['number'];
    return path == null ? b.name : '${b.name.replaceAll('_', ' ')} · $path';
  }

  /// Environments this session can work in, default first.
  List<AgentEnvironment> _environments(AgentSession s) {
    final servers = ref.read(serversProvider);
    final serverEnvs = [
      for (final sv in servers)
        ?ref.read(serverEnvProvider(sv.id)),
    ];
    final local = ref.read(localWorkspaceProvider).env;
    final out = <AgentEnvironment>[];
    final target = s.target;
    if (target != null && target.startsWith('server:')) {
      out.addAll(serverEnvs.where((e) => e.id == target));
    }
    if (s.mode != AgentMode.ops && local != null) out.add(local);
    for (final e in serverEnvs) {
      if (!out.contains(e)) out.add(e);
    }
    if (s.mode == AgentMode.ops && local != null && !out.contains(local)) out.add(local);
    for (final e in out) {
      e.activeSession = s.id;
    }
    return out;
  }

  /// Runs a kit probe on a server for the agent, recorded in the audit log.
  Future<String> _kitExec(String serverId, String command) async {
    final server = ref.read(serversProvider).where((x) => x.id == serverId).firstOrNull;
    final conn = await ref.read(sshPoolProvider).connect(serverId);
    final r = await conn.run('sh -c ${shellQuote(command)}', timeout: const Duration(seconds: 60));
    ref.read(auditLogProvider.notifier).record(
      serverId: serverId,
      serverName: server?.name ?? serverId,
      source: AuditSource.agent,
      command: command,
      exitCode: r.exitCode,
      elapsed: r.elapsed,
    );
    return [r.stdout, r.stderr].where((x) => x.trim().isNotEmpty).join('\n');
  }

  List<AgentTool> _tools(AgentSession s, List<AgentEnvironment> envs) {
    final mode = s.mode;
    final repo = ref.read(repoContextProvider);
    final gh = ref.read(githubProvider);
    final ws = ref.read(workspaceProvider);
    final servers = ref.read(serversProvider);
    final changes = ref.read(changesProvider.notifier);
    final dossiers = ref.read(dossiersProvider.notifier);
    final hasLocal = envs.any((e) => e.kind == EnvKind.workspace);

    final tools = <AgentTool>[];
    if (envs.isNotEmpty) {
      tools.addAll(envTools(
        envs,
        allowWrites: mode != AgentMode.ask,
        remember: (env, note) async => dossiers.add(env.id, note),
      ).map((t) => hasLocal ? _Notifying(t, changes.syncFromWorkspace) : t));
    }
    if (mode != AgentMode.ops && repo != null && !hasLocal) {
      final all = repoTools(repo);
      tools.addAll(mode == AgentMode.build ? all.map((t) => _Notifying(t, () async => changes.touch())) : all.where((t) => t.risk == ToolRisk.read));
    }
    if (gh != null && ws != null) {
      tools.addAll(githubTools(gh, ws.ref).where((t) => mode == AgentMode.build || t.risk == ToolRisk.read));
    }
    if (servers.isNotEmpty) {
      // Snapshots and the server list; shell access comes from env tools.
      tools.addAll(opsTools(servers: servers, pool: ref.read(sshPoolProvider)).where((t) => t.name != 'run_command'));
      tools.addAll(slashdTools(servers: servers, connect: (id) => ref.read(slashdProvider(id).future)));
      tools.add(securityTool(servers: servers, pool: ref.read(sshPoolProvider)));
      tools.add(diskTool(servers: servers, pool: ref.read(sshPoolProvider)));
    }
    // Network recon works with or without servers; servers add vantage points.
    tools.addAll(kitAgentTools(servers: servers, exec: (id, cmd) => _kitExec(id, cmd)));
    final seen = <String>{};
    return [for (final t in tools) if (seen.add(t.name)) t];
  }

  Future<void> send(String prompt) async {
    final s = session;
    final llm = ref.read(llmProvider);
    if (s == null || state.running || prompt.trim().isEmpty) return;
    if (llm == null) {
      state = state.copyWith(error: 'Add an AI provider in Settings first.');
      return;
    }

    final sessions = ref.read(agentSessionsProvider.notifier);
    var current = s.copyWith(
      history: [...s.history, Message.user(prompt.trim())],
      title: s.history.isEmpty && s.title == 'New session' ? _titleFrom(prompt) : null,
      updatedAt: DateTime.now(),
    );
    sessions.save(current);

    final settings = ref.read(aiSettingsProvider).value;
    final ws = ref.read(workspaceProvider);
    final envs = _environments(s);
    final agent = _agent = Agent(
      llm: llm,
      system: systemPrompt(
        s.mode,
        repo: ws?.ref.fullName,
        branch: ws?.branch,
        servers: [for (final sv in ref.read(serversProvider)) sv.name],
        environments: [
          for (final e in envs)
            EnvBrief(
              name: e.name,
              describe: e.describe,
              cwd: e.cwd,
              policy: e.policy.blurb,
              dossier: ref.read(dossiersProvider.notifier).of(e.id),
            ),
        ],
      ),
      tools: _tools(s, envs),
      effort: settings?.effort,
      approve: (call, tool, label) async {
        final pending = PendingApproval(call, label);
        state = state.copyWith(approval: pending);
        final ok = await pending.decision;
        if (ref.mounted) state = state.copyWith(clearApproval: true);
        return ok;
      },
    );

    state = state.copyWith(running: true, text: '', thinking: '', clearError: true);
    try {
      await for (final e in agent.run(current.history)) {
        if (!ref.mounted) return;
        switch (e) {
          case AgentText(:final delta):
            state = state.copyWith(text: state.text + delta);
          case AgentThinking(:final delta):
            state = state.copyWith(thinking: state.thinking + delta);
          case AgentToolStarted(:final call, :final label, :final risk):
            state = state.copyWith(tools: {
              ...state.tools,
              call.id: ToolActivity(id: call.id, name: call.name, label: label, risk: risk),
            });
          case AgentToolFinished(:final call, :final output, :final elapsed):
            final activity = state.tools[call.id];
            if (activity != null) {
              state = state.copyWith(tools: {...state.tools, call.id: activity.finish(output, elapsed)});
            }
          case AgentMessage(:final message):
            current = current.copyWith(history: [...current.history, message], updatedAt: DateTime.now());
            sessions.save(current);
            if (message.role == Role.assistant) state = state.copyWith(text: '', thinking: '');
          case AgentDone(:final usage, :final stopReason):
            current = current.copyWith(usage: current.usage + usage);
            sessions.save(current);
            if (stopReason == StopReason.refusal) {
              state = state.copyWith(error: 'The model declined this request.');
            } else if (stopReason == StopReason.maxTokens) {
              state = state.copyWith(error: 'The run hit its length or step limit. Say “continue” to keep going.');
            }
        }
      }
    } catch (e) {
      if (ref.mounted) state = state.copyWith(error: '$e');
    } finally {
      _agent = null;
      if (ref.mounted) state = state.copyWith(running: false, text: '', thinking: '', clearApproval: true);
    }
  }

  void stop() {
    _agent?.cancel();
    state.approval?.resolve(false);
  }

  void answerApproval(bool allow) => state.approval?.resolve(allow);

  void setMode(AgentMode mode) {
    final s = session;
    if (s == null || state.running) return;
    ref.read(agentSessionsProvider.notifier).save(s.copyWith(mode: mode));
  }

  static String _titleFrom(String prompt) {
    final line = prompt.trim().split('\n').first;
    return line.length <= 48 ? line : '${line.substring(0, 47)}…';
  }
}

/// Wraps a staging tool so the shared changeset notifies listeners.
class _Notifying extends AgentTool {
  _Notifying(this.inner, this.onRun);

  final AgentTool inner;
  final Future<void> Function() onRun;

  @override
  String get name => inner.name;
  @override
  String get description => inner.description;
  @override
  Map<String, Object?> get parameters => inner.parameters;
  @override
  ToolRisk get risk => inner.risk;
  @override
  ToolRisk riskFor(Map<String, Object?> input) => inner.riskFor(input);
  @override
  String label(Map<String, Object?> input) => inner.label(input);

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    final out = await inner.run(input);
    if (inner.risk != ToolRisk.read) await onRun();
    return out;
  }
}

final agentProvider = NotifierProvider.family<AgentController, AgentRun, String>(AgentController.new);

/// Starts a session and sends its first message. Returns the session id.
/// Used by commands and "Fix with agent" / "Diagnose" buttons everywhere.
String startAgent(WidgetRef ref, {required AgentMode mode, required String prompt, String? title, String? target}) {
  final session = ref.read(agentSessionsProvider.notifier).create(mode: mode, title: title ?? 'New session', target: target);
  unawaited(ref.read(agentProvider(session.id).notifier).send(prompt));
  return session.id;
}
