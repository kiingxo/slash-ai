import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../ai/agent/prompts.dart';
import '../ai/ai_settings.dart';
import '../app/routes.dart';
import '../core/util/fuzzy.dart';
import '../design/design.dart';
import '../features/agent/agent_state.dart';
import '../features/agent/delegate_state.dart';
import '../features/settings/theme_state.dart';
import '../github/github_state.dart';
import '../github/models.dart';
import '../kit/kit_tools.dart';
import '../ops/agents/cli_agents.dart';
import '../ops/ops_state.dart';
import 'command.dart';

void _go(CommandContext c, String location) => c.context.go(location);

void _needs(CommandContext c, String message) => showToast(c.context, message, tone: Tone.warning);

RepoRef? _repo(CommandContext c) => c.ref.read(workspaceProvider)?.ref;

void _agent(CommandContext c, AgentMode mode, String prompt, {String? title, String? target}) {
  if (c.ref.read(llmProvider) == null) {
    _needs(c, 'Add an AI provider in Settings first.');
    _go(c, Routes.settings);
    return;
  }
  final id = startAgent(c.ref, mode: mode, prompt: prompt, title: title, target: target);
  _go(c, Routes.agentSession(id));
}

/// Every built-in command.
final List<SlashCommand> builtInCommands = [
  // ── Agent ──────────────────────────────────────────────────────────────
  for (final agent in CliAgent.values)
    SlashCommand(
      name: agent.binary,
      title: 'Delegate to ${agent.label} on a server',
      hint: 'server task',
      description: 'Runs ${agent.label} headless on your server and streams its work to the phone.',
      icon: Icons.smart_toy_outlined,
      group: 'Agent',
      run: (c) async {
        final servers = c.ref.read(serversProvider);
        final parts = c.args.trim().isEmpty ? const <String>[] : c.args.trim().split(RegExp(r'\s+'));
        final server = parts.isEmpty
            ? null
            : servers.where((s) => s.name.toLowerCase() == parts.first.toLowerCase() || s.host.toLowerCase() == parts.first.toLowerCase()).firstOrNull;
        if (server != null && parts.length > 1) {
          final avail = await c.ref.read(cliAvailabilityProvider(server.id).future);
          if (avail.installed.contains(agent)) {
            final id = await c.ref.read(delegateRunsProvider.notifier).start(
              serverId: server.id,
              agent: agent,
              autonomy: CliAutonomy.readOnly,
              prompt: parts.skip(1).join(' '),
            );
            if (c.context.mounted) c.context.go(Routes.delegateRun(id));
            return;
          }
        }
        if (c.context.mounted) c.context.go(Routes.delegate(server: server?.id, agent: agent.name));
      },
    ),
  SlashCommand(
    name: 'on',
    aliases: ['op'],
    title: 'Work on a server',
    hint: 'server task',
    description: 'The agent goes into the server and does the task. Changes are journaled and undoable.',
    icon: Icons.dns_rounded,
    group: 'Agent',
    run: (c) async {
      final servers = c.ref.read(serversProvider);
      final parts = c.args.split(RegExp(r'\s+'));
      final name = parts.first.toLowerCase();
      final server = servers.where((s) => s.name.toLowerCase() == name || s.host.toLowerCase() == name).firstOrNull;
      if (server == null || parts.length < 2) {
        return _needs(c, servers.isEmpty ? 'Add a server first.' : 'Usage: /on ${servers.first.name} restart the api and check it is healthy');
      }
      _agent(c, AgentMode.ops, parts.skip(1).join(' '), target: 'server:${server.id}');
    },
  ),
  SlashCommand(
    name: 'ask-ops',
    aliases: ['operate', 'investigate'],
    title: 'Ask the ops agent',
    hint: 'what to check or fix',
    description: 'Agent with your servers and the kit: investigates, runs checks, proposes fixes.',
    icon: Icons.auto_awesome_rounded,
    group: 'Agent',
    run: (c) async {
      if (c.args.isEmpty) {
        final s = c.ref.read(agentSessionsProvider.notifier).create(mode: AgentMode.ops);
        return _go(c, Routes.agentSession(s.id));
      }
      _agent(c, AgentMode.ops, c.args);
    },
  ),
  SlashCommand(
    name: 'build',
    aliases: ['do', 'make'],
    title: 'Build something',
    hint: 'what to change',
    description: 'Agent explores the repo and stages a change for review.',
    icon: Icons.auto_awesome_rounded,
    group: 'Agent',
    run: (c) async {
      if (c.args.isEmpty) {
        final s = c.ref.read(agentSessionsProvider.notifier).create(mode: AgentMode.build);
        return _go(c, Routes.agentSession(s.id));
      }
      _agent(c, AgentMode.build, c.args);
    },
  ),
  SlashCommand(
    name: 'ask',
    aliases: ['q', 'explain'],
    title: 'Ask about the code',
    hint: 'question',
    description: 'Read-only answers grounded in the repo, CI and history.',
    icon: Icons.forum_rounded,
    group: 'Agent',
    run: (c) async {
      if (c.args.isEmpty) {
        final s = c.ref.read(agentSessionsProvider.notifier).create(mode: AgentMode.ask);
        return _go(c, Routes.agentSession(s.id));
      }
      _agent(c, AgentMode.ask, c.args);
    },
  ),
  SlashCommand(
    name: 'fix',
    title: 'Fix an issue',
    hint: '#issue',
    description: 'Reads the issue, finds the cause and stages a fix.',
    icon: Icons.healing_rounded,
    group: 'Agent',
    run: (c) async {
      final n = parseNumber(c.args);
      final repo = _repo(c);
      if (n == null || repo == null) return _needs(c, 'Usage: /fix #123 (with a repo selected)');
      _agent(
        c,
        AgentMode.build,
        'Fix issue #$n in ${repo.fullName}. Read the issue and its comments with get_issue, '
        'find the root cause in the code, and stage a minimal, well-tested fix.',
        title: 'Fix #$n',
      );
    },
  ),
  SlashCommand(
    name: 'review',
    title: 'AI review a pull request',
    hint: '#pr',
    description: 'Opens the PR and drafts review comments for you to post.',
    icon: Icons.rate_review_rounded,
    group: 'Agent',
    run: (c) async {
      final n = parseNumber(c.args);
      final repo = _repo(c);
      if (n == null || repo == null) return _go(c, Routes.pulls);
      _go(c, '${Routes.pull(repo, n)}?review=1');
    },
  ),
  SlashCommand(
    name: 'diagnose',
    aliases: ['why'],
    title: 'Diagnose failing CI',
    description: 'Reads the latest failing run’s logs and explains the cause.',
    icon: Icons.bug_report_rounded,
    group: 'Agent',
    run: (c) async {
      final repo = _repo(c);
      if (repo == null) return _needs(c, 'Pick a repository first.');
      _agent(
        c,
        AgentMode.ask,
        'Find the most recent failing GitHub Actions run in ${repo.fullName} (list_ci_runs), '
        'read its failure logs, and explain the root cause and the fix. ${c.args}',
        title: 'Diagnose CI',
      );
    },
  ),
  SlashCommand(
    name: 'incident',
    aliases: ['oncall'],
    title: 'Investigate a server',
    hint: 'server or symptom',
    description: 'Ops agent checks health and logs, proposing commands for your OK.',
    icon: Icons.local_fire_department_rounded,
    group: 'Agent',
    run: (c) async {
      if (c.ref.read(serversProvider).isEmpty) {
        _needs(c, 'Add a server in Ops first.');
        return _go(c, Routes.ops);
      }
      _agent(
        c,
        AgentMode.ops,
        c.args.isEmpty
            ? 'Check the health of all my servers and tell me if anything needs attention.'
            : 'Investigate: ${c.args}',
        title: 'Incident',
      );
    },
  ),
  SlashCommand(
    name: 'new',
    title: 'New agent session',
    icon: Icons.add_comment_rounded,
    group: 'Agent',
    run: (c) async {
      final s = c.ref.read(agentSessionsProvider.notifier).create(mode: AgentMode.build);
      _go(c, Routes.agentSession(s.id));
    },
  ),
  SlashCommand(
    name: 'ship',
    aliases: ['commit', 'changes'],
    title: 'Review & ship staged changes',
    description: 'Diff, commit message, branch and pull request in one step.',
    icon: Icons.rocket_launch_rounded,
    group: 'Code',
    run: (c) async => _go(c, Routes.changes),
  ),

  // ── Navigation ─────────────────────────────────────────────────────────
  SlashCommand(name: 'home', title: 'Pulse', icon: Icons.space_dashboard_rounded, group: 'Go to', run: (c) async => _go(c, Routes.home)),
  SlashCommand(name: 'agent', title: 'Agent sessions', icon: Icons.auto_awesome_rounded, group: 'Go to', run: (c) async => _go(c, Routes.agent)),
  SlashCommand(
    name: 'open',
    aliases: ['code', 'file'],
    title: 'Open file',
    hint: 'path',
    icon: Icons.code_rounded,
    group: 'Go to',
    run: (c) async => _go(c, c.args.isEmpty ? Routes.code : Routes.codeFile(c.args)),
  ),
  SlashCommand(name: 'prs', aliases: ['pulls'], title: 'Pull requests', icon: Icons.merge_type_rounded, group: 'Go to', run: (c) async => _go(c, Routes.pulls)),
  SlashCommand(
    name: 'issues',
    title: 'Issues',
    hint: '#number',
    icon: Icons.adjust_rounded,
    group: 'Go to',
    run: (c) async {
      final n = parseNumber(c.args);
      final repo = _repo(c);
      _go(c, n != null && repo != null ? Routes.issue(repo, n) : Routes.issues);
    },
  ),
  SlashCommand(name: 'ci', aliases: ['actions', 'runs'], title: 'CI runs', icon: Icons.play_circle_outline_rounded, group: 'Go to', run: (c) async => _go(c, Routes.actions)),
  SlashCommand(name: 'ops', aliases: ['servers', 'fleet'], title: 'Fleet', icon: Icons.dns_rounded, group: 'Go to', run: (c) async => _go(c, Routes.ops)),
  SlashCommand(name: 'handoff', aliases: ['shift', 'handover'], title: 'On-call handoff report', icon: Icons.assignment_turned_in_outlined, group: 'Go to', run: (c) async => c.context.go(Routes.handoff)),
  SlashCommand(name: 'uptime', aliases: ['sla', 'slo'], title: 'Uptime and status history', icon: Icons.monitor_heart_outlined, group: 'Go to', run: (c) async => c.context.go(Routes.uptime)),
  SlashCommand(name: 'audit', aliases: ['history', 'log', 'who'], title: 'Audit log of server commands', icon: Icons.receipt_long_outlined, group: 'Go to', run: (c) async => c.context.go(Routes.audit())),
  SlashCommand(name: 'fleet-run', aliases: ['run', 'all', 'everywhere'], title: 'Run a command on every server', icon: Icons.terminal_rounded, group: 'Go to', run: (c) async => c.context.go(Routes.fleetRun)),
  SlashCommand(name: 'alerts', aliases: ['incidents', 'notify', 'webhooks'], title: 'Alerts and incidents', icon: Icons.notifications_active_outlined, group: 'Go to', run: (c) async => c.context.go(Routes.alerts)),
  SlashCommand(name: 'workspace', aliases: ['sandbox', 'local'], title: 'Workspace on this phone', icon: Icons.phone_iphone_rounded, group: 'Go to', run: (c) async => c.context.push(Routes.workspace)),
  SlashCommand(name: 'insights', aliases: ['pulse', 'report'], title: 'Repo insights', icon: Icons.insights_rounded, group: 'Go to', run: (c) async => _go(c, Routes.insights)),
  SlashCommand(name: 'settings', aliases: ['prefs'], title: 'Settings', icon: Icons.tune_rounded, group: 'Go to', run: (c) async => _go(c, Routes.settings)),

  // ── Ops ────────────────────────────────────────────────────────────────
  SlashCommand(
    name: 'ssh',
    aliases: ['term', 'terminal'],
    title: 'Open a terminal',
    hint: 'server',
    icon: Icons.terminal_rounded,
    group: 'Ops',
    run: (c) async {
      final servers = c.ref.read(serversProvider);
      if (servers.isEmpty) return _go(c, Routes.ops);
      final match = c.args.isEmpty ? servers.first : fuzzyRank(c.args, servers, (s) => '${s.name} ${s.host}').firstOrNull;
      if (match == null) return _needs(c, 'No server matches “${c.args}”.');
      _go(c, Routes.terminal(match.id));
    },
  ),
  SlashCommand(
    name: 'sentinel',
    aliases: ['watch', 'mcp', 'listener'],
    title: 'Server sentinel: alerts and AI diagnosis from the box',
    hint: 'server',
    icon: Icons.radar_rounded,
    group: 'Ops',
    run: (c) async {
      final servers = c.ref.read(serversProvider);
      if (servers.isEmpty) return _go(c, Routes.ops);
      final match = c.args.isEmpty ? servers.first : fuzzyRank(c.args, servers, (s) => '${s.name} ${s.host}').firstOrNull;
      if (match == null) return _needs(c, 'No server matches “${c.args}”.');
      unawaited(c.context.push(Routes.sentinel(match.id)));
    },
  ),
  SlashCommand(
    name: 'server',
    aliases: ['status'],
    title: 'Server dashboard',
    hint: 'server',
    icon: Icons.monitor_heart_rounded,
    group: 'Ops',
    run: (c) async {
      final servers = c.ref.read(serversProvider);
      final match = c.args.isEmpty ? servers.firstOrNull : fuzzyRank(c.args, servers, (s) => '${s.name} ${s.host}').firstOrNull;
      _go(c, match == null ? Routes.ops : Routes.server(match.id));
    },
  ),
  SlashCommand(
    name: 'logs',
    title: 'Tail container logs',
    hint: 'container',
    icon: Icons.receipt_long_rounded,
    group: 'Ops',
    run: (c) async {
      final servers = c.ref.read(serversProvider);
      if (servers.isEmpty || c.args.isEmpty) return _go(c, Routes.ops);
      _go(c, Routes.logs(servers.first.id, kind: 'container', name: c.args.split(' ').first));
    },
  ),

  // ── Workspace ──────────────────────────────────────────────────────────
  SlashCommand(
    name: 'repo',
    title: 'Switch repository',
    hint: 'owner/name',
    icon: Icons.folder_copy_rounded,
    group: 'Workspace',
    run: (c) async {
      final repos = await c.ref.read(reposProvider.future);
      final match = fuzzyRank(c.args, repos, (r) => r.ref.fullName).firstOrNull;
      if (match == null) return _needs(c, 'No repository matches “${c.args}”.');
      await c.ref.read(workspaceProvider.notifier).select(match);
      if (c.context.mounted) showToast(c.context, 'Switched to ${match.ref.fullName}', tone: Tone.success);
    },
  ),
  SlashCommand(
    name: 'branch',
    aliases: ['checkout'],
    title: 'Switch branch',
    hint: 'branch',
    icon: Icons.alt_route_rounded,
    group: 'Workspace',
    run: (c) async {
      final ws = c.ref.read(workspaceProvider);
      if (ws == null) return _needs(c, 'Pick a repository first.');
      final branches = await c.ref.read(branchesProvider(ws.ref).future);
      final match = fuzzyRank(c.args, branches, (b) => b).firstOrNull;
      if (match == null) return _needs(c, 'No branch matches “${c.args}”.');
      await c.ref.read(workspaceProvider.notifier).switchBranch(match);
      if (c.context.mounted) showToast(c.context, 'On $match', tone: Tone.success);
    },
  ),
  SlashCommand(
    name: 'model',
    title: 'Switch AI model',
    hint: 'model id',
    icon: Icons.memory_rounded,
    group: 'Workspace',
    run: (c) async {
      if (c.args.isEmpty) return _go(c, Routes.settings);
      await c.ref.read(aiSettingsProvider.notifier).setModel(c.args);
      if (c.context.mounted) showToast(c.context, 'Model set to ${c.args}', tone: Tone.success);
    },
  ),
  SlashCommand(
    name: 'theme',
    title: 'Toggle light / dark',
    icon: Icons.contrast_rounded,
    group: 'Workspace',
    run: (c) async => c.ref.read(themeModeProvider.notifier).toggle(),
  ),
  // ── Kit ────────────────────────────────────────────────────────────────
  for (final t in kitTools)
    SlashCommand(
      name: t.id,
      title: '${t.title}: ${t.blurb}',
      hint: t.hint.isEmpty ? null : t.hint.split(' ').first,
      icon: t.icon,
      group: 'Kit',
      run: (c) async => c.context.push(Routes.kitTool(t.id, input: c.args.isEmpty && t.needsInput ? null : c.args)),
    ),
  SlashCommand(name: 'kit', aliases: ['tools', 'recon'], title: 'Operator kit', icon: Icons.handyman_outlined, group: 'Go to', run: (c) async => c.context.go(Routes.kit)),
];

SlashCommand? findCommand(String name) =>
    builtInCommands.where((c) => c.matches(name.toLowerCase())).firstOrNull;
