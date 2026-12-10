import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/agents/cli_agents.dart';

void main() {
  group('cliCommand', () {
    test('claude maps autonomy to permission modes and quotes the prompt', () {
      final c = cliCommand(CliAgent.claude, prompt: "why is nginx 502'ing?", autonomy: CliAutonomy.readOnly);
      expect(c, contains('claude -p'));
      expect(c, contains('--output-format stream-json --verbose'));
      expect(c, contains('--permission-mode plan'));
      expect(c, contains(r"'why is nginx 502'\''ing?'"));
      expect(cliCommand(CliAgent.claude, prompt: 'x', autonomy: CliAutonomy.edits), contains('--permission-mode acceptEdits'));
      expect(cliCommand(CliAgent.claude, prompt: 'x', autonomy: CliAutonomy.full), contains('bypassPermissions'));
      expect(cliCommand(CliAgent.claude, prompt: 'x', autonomy: CliAutonomy.readOnly, resume: 'abc'), contains("--resume 'abc'"));
    });

    test('codex uses exec --json with a sandbox', () {
      final c = cliCommand(CliAgent.codex, prompt: 'hi', autonomy: CliAutonomy.readOnly);
      expect(c, startsWith('codex exec --json --skip-git-repo-check --sandbox read-only'));
      expect(cliCommand(CliAgent.codex, prompt: 'x', autonomy: CliAutonomy.edits), contains('--sandbox workspace-write'));
      expect(cliCommand(CliAgent.codex, prompt: 'x', autonomy: CliAutonomy.readOnly, resume: 't1'), contains("resume 't1' 'x'"));
    });

    test('gemini uses approval modes', () {
      expect(cliCommand(CliAgent.gemini, prompt: 'x', autonomy: CliAutonomy.edits), contains('--approval-mode auto_edit'));
    });

    test('wrapper reads a lent key from stdin, never argv', () {
      final w = cliWrapper('claude -p x', cwd: '/srv/api', lendKeyEnv: 'ANTHROPIC_API_KEY');
      expect(w, contains('read -r __k'));
      expect(w, contains('ANTHROPIC_API_KEY'));
      expect(w, isNot(contains('sk-')));
      expect(w, contains('/srv/api'));
    });
  });

  group('parseCliLine', () {
    test('claude stream-json', () {
      final init = parseCliLine(CliAgent.claude, '{"type":"system","subtype":"init","session_id":"s1","model":"claude-opus-5-5","tools":["Bash","Read"]}');
      expect(init.single, isA<CliStarted>().having((e) => e.sessionId, 'session', 's1'));
      final tool = parseCliLine(
        CliAgent.claude,
        '{"type":"assistant","message":{"content":[{"type":"text","text":"Checking."},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"systemctl status nginx"}}]}}',
      );
      expect(tool.first, isA<CliText>());
      expect(tool.last, isA<CliToolCall>().having((e) => e.summary, 'summary', 'systemctl status nginx'));
      final result = parseCliLine(
        CliAgent.claude,
        '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"active (running)"}]}]}}',
      );
      expect(result.single, isA<CliToolResult>().having((e) => e.output, 'output', 'active (running)'));
      final done = parseCliLine(CliAgent.claude, '{"type":"result","subtype":"success","is_error":false,"num_turns":3,"result":"All good","session_id":"s1","total_cost_usd":0.0421}');
      expect(done.single, isA<CliDone>().having((e) => e.costUsd, 'cost', 0.0421).having((e) => e.turns, 'turns', 3));
    });

    test('codex jsonl', () {
      expect(parseCliLine(CliAgent.codex, '{"type":"thread.started","thread_id":"th"}').single, isA<CliStarted>());
      final start = parseCliLine(CliAgent.codex, '{"type":"item.started","item":{"id":"i1","type":"command_execution","command":"uptime","status":"in_progress"}}');
      expect(start.single, isA<CliToolCall>().having((e) => e.summary, 'cmd', 'uptime'));
      final end = parseCliLine(
        CliAgent.codex,
        '{"type":"item.completed","item":{"id":"i1","type":"command_execution","command":"uptime","aggregated_output":"up 3 days","exit_code":0,"status":"completed"}}',
      );
      expect(end.single, isA<CliToolResult>().having((e) => e.isError, 'err', false));
      final files = parseCliLine(CliAgent.codex, '{"type":"item.completed","item":{"id":"i2","type":"file_change","changes":[{"path":"a.conf","kind":"update"}],"status":"completed"}}');
      expect(files.single, isA<CliFileChange>());
      expect(parseCliLine(CliAgent.codex, '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}').single, isA<CliDone>());
    });

    test('non-JSON lines become noise', () {
      expect(parseCliLine(CliAgent.claude, 'npm WARN something').single, isA<CliNoise>());
      expect(parseCliLine(CliAgent.claude, '   '), isEmpty);
    });
  });
}
