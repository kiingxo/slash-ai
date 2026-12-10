import 'dart:async';
import 'dart:convert';

import '../parsers.dart' show shellQuote;
import '../ssh_service.dart';

/// Coding agents that can run headless on a server, driven from the phone.
enum CliAgent {
  claude('Claude Code', 'claude', 'anthropic', 'ANTHROPIC_API_KEY'),
  codex('Codex', 'codex', 'openai', 'CODEX_API_KEY'),
  gemini('Gemini CLI', 'gemini', 'gemini', 'GEMINI_API_KEY');

  const CliAgent(this.label, this.binary, this.providerId, this.keyEnv);

  final String label;
  final String binary;

  /// Slash's own provider whose key can be lent to this agent.
  final String providerId;
  final String keyEnv;
}

/// How much the delegated agent may do on the server.
enum CliAutonomy {
  readOnly('Read-only', 'Looks, never changes anything.'),
  edits('Edit files', 'Edits files in the working directory; no arbitrary commands without its own checks.'),
  full('Full access', 'Runs anything without asking. Only on boxes you can rebuild.');

  const CliAutonomy(this.label, this.blurb);

  final String label;
  final String blurb;
}

/// What a server has installed.
class CliAvailability {
  const CliAvailability(this.installed, this.versions);

  final Set<CliAgent> installed;
  final Map<CliAgent, String> versions;

  static const none = CliAvailability({}, {});
}

/// Detects which agents are installed (login shells, so nvm/npm paths count).
Future<CliAvailability> detectCliAgents(SshConnection conn) async {
  const script = r'''
for b in claude codex gemini; do
  p=$(command -v "$b" 2>/dev/null) || continue
  v=$("$p" --version 2>/dev/null | head -1)
  printf '%s\t%s\n' "$b" "$v"
done
''';
  final r = await conn.runRaw('bash -lc ${shellQuote(script)} 2>/dev/null || sh -lc ${shellQuote(script)}', timeout: const Duration(seconds: 20));
  final installed = <CliAgent>{};
  final versions = <CliAgent, String>{};
  for (final line in const LineSplitter().convert(r.stdoutText)) {
    final parts = line.split('\t');
    final agent = CliAgent.values.where((a) => a.binary == parts.first).firstOrNull;
    if (agent == null) continue;
    installed.add(agent);
    if (parts.length > 1 && parts[1].trim().isNotEmpty) versions[agent] = parts[1].trim();
  }
  return CliAvailability(installed, versions);
}

/// Builds the headless command line for [agent].
String cliCommand(
  CliAgent agent, {
  required String prompt,
  required CliAutonomy autonomy,
  String? model,
  String? resume,
  int maxTurns = 40,
  String? systemPrompt,
}) {
  final q = shellQuote;
  switch (agent) {
    case CliAgent.claude:
      final mode = switch (autonomy) {
        CliAutonomy.readOnly => 'plan',
        CliAutonomy.edits => 'acceptEdits',
        CliAutonomy.full => 'bypassPermissions',
      };
      return [
        'claude -p ${q(prompt)}',
        '--output-format stream-json --verbose',
        '--permission-mode $mode',
        if (autonomy == CliAutonomy.edits) '--permission-prompts none',
        '--max-turns $maxTurns',
        if (model != null && model.isNotEmpty) '--model ${q(model)}',
        if (resume != null) '--resume ${q(resume)}',
        if (systemPrompt != null) '--append-system-prompt ${q(systemPrompt)}',
      ].join(' ');
    case CliAgent.codex:
      final sandbox = switch (autonomy) {
        CliAutonomy.readOnly => '--sandbox read-only',
        CliAutonomy.edits => '--sandbox workspace-write',
        CliAutonomy.full => '--dangerously-bypass-approvals-and-sandbox',
      };
      return [
        'codex exec --json --skip-git-repo-check',
        sandbox,
        if (model != null && model.isNotEmpty) '-m ${q(model)}',
        if (resume != null) 'resume ${q(resume)}',
        q(systemPrompt == null ? prompt : '$systemPrompt\n\n$prompt'),
      ].join(' ');
    case CliAgent.gemini:
      final mode = switch (autonomy) {
        CliAutonomy.readOnly => 'plan',
        CliAutonomy.edits => 'auto_edit',
        CliAutonomy.full => 'yolo',
      };
      return [
        'gemini -p ${q(systemPrompt == null ? prompt : '$systemPrompt\n\n$prompt')}',
        '--output-format stream-json',
        '--approval-mode $mode',
        if (model != null && model.isNotEmpty) '-m ${q(model)}',
        if (resume != null) '--resume ${q(resume)}',
      ].join(' ');
  }
}

/// Wraps [command] to run in [cwd] under a login shell. When [lendKey] is
/// set the key is read from stdin (never argv, so it is not in `ps`).
String cliWrapper(String command, {String? cwd, String? lendKeyEnv}) {
  final body = [
    if (lendKeyEnv != null) 'IFS= read -r __k; export $lendKeyEnv="\$__k"; unset __k',
    if (cwd != null && cwd.isNotEmpty) 'cd ${cwd == '~' ? r'"$HOME"' : shellQuote(cwd)} || exit 97',
    'exec $command',
  ].join('\n');
  return 'if command -v bash >/dev/null 2>&1; then exec bash -lc ${shellQuote(body)}; else exec sh -lc ${shellQuote(body)}; fi';
}

/// A normalized step from any agent's event stream.
sealed class CliEvent {
  const CliEvent();
}

class CliStarted extends CliEvent {
  const CliStarted({this.sessionId, this.model, this.tools = const []});

  final String? sessionId;
  final String? model;
  final List<String> tools;
}

class CliText extends CliEvent {
  const CliText(this.text, {this.thinking = false});

  final String text;
  final bool thinking;
}

class CliToolCall extends CliEvent {
  const CliToolCall({required this.id, required this.name, required this.summary, this.input});

  final String id;
  final String name;
  final String summary;
  final Object? input;
}

class CliToolResult extends CliEvent {
  const CliToolResult({required this.id, required this.output, this.isError = false, this.exitCode});

  final String id;
  final String output;
  final bool isError;
  final int? exitCode;
}

class CliFileChange extends CliEvent {
  const CliFileChange(this.changes);

  /// (path, add|update|delete)
  final List<(String, String)> changes;
}

class CliDone extends CliEvent {
  const CliDone({this.sessionId, this.costUsd, this.turns, this.isError = false, this.message, this.inputTokens, this.outputTokens});

  final String? sessionId;
  final double? costUsd;
  final int? turns;
  final bool isError;
  final String? message;
  final int? inputTokens;
  final int? outputTokens;
}

class CliError extends CliEvent {
  const CliError(this.message);

  final String message;
}

/// Stderr or non-JSON output, shown dimmed.
class CliNoise extends CliEvent {
  const CliNoise(this.text);

  final String text;
}

String _summarize(String name, Object? input) {
  if (input is! Map) return '';
  for (final k in const ['command', 'cmd', 'file_path', 'path', 'pattern', 'url', 'query', 'description']) {
    final v = input[k];
    if (v is String && v.isNotEmpty) return v.length > 160 ? '${v.substring(0, 160)}…' : v;
  }
  return '';
}

String _contentText(Object? c) {
  if (c is String) return c;
  if (c is List) {
    return c.map((e) => e is Map && e['text'] is String ? e['text'] as String : (e is String ? e : '')).where((s) => s.isNotEmpty).join('\n');
  }
  return c == null ? '' : '$c';
}

/// Parses one JSONL line from [agent] into zero or more events.
List<CliEvent> parseCliLine(CliAgent agent, String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return const [];
  Object? json;
  try {
    json = jsonDecode(trimmed);
  } on FormatException {
    return [CliNoise(trimmed)];
  }
  if (json is! Map<String, dynamic>) return [CliNoise(trimmed)];
  final type = json['type'];
  return switch (agent) {
    CliAgent.claude => _claude(type, json),
    CliAgent.codex => _codex(type, json),
    CliAgent.gemini => _gemini(type, json),
  };
}

List<CliEvent> _claude(Object? type, Map<String, dynamic> j) {
  switch (type) {
    case 'system':
      if (j['subtype'] == 'init') {
        return [
          CliStarted(
            sessionId: j['session_id'] as String?,
            model: j['model'] as String?,
            tools: [for (final t in (j['tools'] as List? ?? const [])) '$t'],
          ),
        ];
      }
      if (j['subtype'] == 'api_retry') return [CliNoise('API retry ${j['attempt']}/${j['max_retries']}: ${j['error'] ?? j['error_status']}')];
      return const [];
    case 'assistant':
      final content = (j['message'] as Map?)?['content'] as List? ?? const [];
      return [
        for (final b in content.whereType<Map<String, dynamic>>())
          if (b['type'] == 'text' && '${b['text']}'.trim().isNotEmpty)
            CliText('${b['text']}')
          else if (b['type'] == 'thinking' && '${b['thinking'] ?? ''}'.trim().isNotEmpty)
            CliText('${b['thinking']}', thinking: true)
          else if (b['type'] == 'tool_use')
            CliToolCall(id: '${b['id']}', name: '${b['name']}', summary: _summarize('${b['name']}', b['input']), input: b['input']),
      ];
    case 'user':
      final content = (j['message'] as Map?)?['content'];
      if (content is! List) return const [];
      return [
        for (final b in content.whereType<Map<String, dynamic>>())
          if (b['type'] == 'tool_result')
            CliToolResult(id: '${b['tool_use_id']}', output: _contentText(b['content']), isError: b['is_error'] == true),
      ];
    case 'result':
      final usage = j['usage'] as Map?;
      return [
        if (j['subtype'] != 'success' && j['subtype'] != null && j['result'] is! String) CliError('Stopped: ${j['subtype']}'),
        CliDone(
          sessionId: j['session_id'] as String?,
          costUsd: (j['total_cost_usd'] as num?)?.toDouble(),
          turns: (j['num_turns'] as num?)?.toInt(),
          isError: j['is_error'] == true,
          message: j['result'] as String?,
          inputTokens: (usage?['input_tokens'] as num?)?.toInt(),
          outputTokens: (usage?['output_tokens'] as num?)?.toInt(),
        ),
      ];
  }
  return const [];
}

List<CliEvent> _codex(Object? type, Map<String, dynamic> j) {
  switch (type) {
    case 'thread.started':
      return [CliStarted(sessionId: j['thread_id'] as String?)];
    case 'item.started':
    case 'item.completed':
      final item = j['item'];
      if (item is! Map<String, dynamic>) return const [];
      final id = '${item['id']}';
      final done = type == 'item.completed';
      switch (item['type']) {
        case 'agent_message':
          return done ? [CliText('${item['text'] ?? ''}')] : const [];
        case 'reasoning':
          return done && '${item['text'] ?? ''}'.trim().isNotEmpty ? [CliText('${item['text']}', thinking: true)] : const [];
        case 'command_execution':
          return done
              ? [
                  CliToolResult(
                    id: id,
                    output: '${item['aggregated_output'] ?? ''}',
                    exitCode: (item['exit_code'] as num?)?.toInt(),
                    isError: item['status'] == 'failed' || item['status'] == 'declined' || ((item['exit_code'] as num?) ?? 0) != 0,
                  ),
                ]
              : [CliToolCall(id: id, name: 'shell', summary: '${item['command'] ?? ''}')];
        case 'file_change':
          return done
              ? [
                  CliFileChange([
                    for (final c in (item['changes'] as List? ?? const []).whereType<Map<String, dynamic>>()) ('${c['path']}', '${c['kind']}'),
                  ]),
                ]
              : const [];
        case 'mcp_tool_call':
          return done
              ? [CliToolResult(id: id, output: _contentText((item['result'] as Map?)?['content']), isError: item['error'] != null)]
              : [CliToolCall(id: id, name: '${item['server']}.${item['tool']}', summary: _summarize('', item['arguments']), input: item['arguments'])];
        case 'web_search':
          return done ? const [] : [CliToolCall(id: id, name: 'web_search', summary: '${item['query'] ?? ''}')];
        case 'error':
          return [CliError('${item['message']}')];
      }
      return const [];
    case 'turn.completed':
      final usage = j['usage'] as Map?;
      return [
        CliDone(
          inputTokens: (usage?['input_tokens'] as num?)?.toInt(),
          outputTokens: (usage?['output_tokens'] as num?)?.toInt(),
        ),
      ];
    case 'turn.failed':
      return [CliError('${(j['error'] as Map?)?['message'] ?? j['error']}'), const CliDone(isError: true)];
    case 'error':
      return [CliError('${j['message']}')];
  }
  return const [];
}

List<CliEvent> _gemini(Object? type, Map<String, dynamic> j) {
  String? str(List<String> keys) {
    for (final k in keys) {
      final v = j[k];
      if (v is String && v.isNotEmpty) return v;
    }
    return null;
  }

  switch (type) {
    case 'init':
      return [CliStarted(sessionId: str(['session_id', 'sessionId']), model: str(['model']))];
    case 'message':
      if (j['role'] == 'user') return const [];
      final text = str(['content', 'text', 'message']);
      return text == null ? const [] : [CliText(text)];
    case 'tool_use':
      final name = str(['tool_name', 'name', 'tool']) ?? 'tool';
      final input = j['parameters'] ?? j['args'] ?? j['input'];
      return [CliToolCall(id: str(['tool_id', 'id']) ?? name, name: name, summary: _summarize(name, input), input: input)];
    case 'tool_result':
      return [
        CliToolResult(
          id: str(['tool_id', 'id']) ?? '',
          output: str(['output', 'result', 'content']) ?? '',
          isError: j['status'] == 'error' || j['error'] != null,
        ),
      ];
    case 'error':
      return [CliError(str(['message', 'error']) ?? 'error')];
    case 'result':
      final stats = j['stats'] as Map?;
      return [
        CliDone(
          sessionId: str(['session_id', 'sessionId']),
          isError: j['status'] == 'error',
          inputTokens: (stats?['input_tokens'] as num?)?.toInt(),
          outputTokens: (stats?['output_tokens'] as num?)?.toInt(),
        ),
      ];
  }
  return const [];
}

/// A running delegated agent: a stream of events and a way to stop it.
class CliRun {
  CliRun._(this.agent, this._channel);

  final CliAgent agent;
  final ExecChannel _channel;
  final _events = StreamController<CliEvent>.broadcast();
  final _all = <CliEvent>[];

  List<CliEvent> get events => List.unmodifiable(_all);
  Stream<CliEvent> get stream => _events.stream;
  bool _finished = false;
  bool get finished => _finished;
  int? exitCode;

  static Future<CliRun> start(
    SshConnection conn,
    CliAgent agent, {
    required String prompt,
    required CliAutonomy autonomy,
    String? cwd,
    String? model,
    String? resume,
    String? lendKey,
    String? systemPrompt,
  }) async {
    final command = cliCommand(agent, prompt: prompt, autonomy: autonomy, model: model, resume: resume, systemPrompt: systemPrompt);
    final ch = await conn.channel(cliWrapper(command, cwd: cwd, lendKeyEnv: lendKey == null ? null : agent.keyEnv));
    final run = CliRun._(agent, ch);
    if (lendKey != null) ch.write(utf8.encode('$lendKey\n'));
    // Claude and Gemini read extra input from stdin when it is a pipe; close it.
    unawaited(Future<void>.delayed(const Duration(milliseconds: 200), () => ch.writeEof()));
    run._pump();
    return run;
  }

  void _emit(CliEvent e) {
    _all.add(e);
    _events.add(e);
  }

  void _pump() {
    var sawDone = false;
    final out = _channel.stdout.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      for (final e in parseCliLine(agent, line)) {
        if (e is CliDone) sawDone = true;
        _emit(e);
      }
    });
    final err = _channel.stderr.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      if (line.trim().isNotEmpty) _emit(CliNoise(line));
    });
    unawaited(_channel.done.whenComplete(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await out.cancel();
      await err.cancel();
      exitCode = _channel.exitCode;
      if (exitCode == 97) _emit(const CliError('Working directory not found on the server.'));
      if (exitCode == 127) _emit(CliError('${agent.binary} is not installed or not on PATH for login shells.'));
      if (!sawDone) _emit(CliDone(isError: (exitCode ?? 0) != 0, message: exitCode == null ? 'Stopped.' : null));
      _finished = true;
      await _events.close();
    }));
  }

  /// Stops the agent (closing the channel hangs up its process).
  void stop() => _channel.close();
}
