import '../../../github/github_client.dart';
import '../../../github/models.dart';
import '../tool.dart';

/// Read access to a repository's issues, pull requests, CI and history,
/// plus (approval-gated) commenting.
List<AgentTool> githubTools(GitHubClient gh, RepoRef repo) => [
  _Fn(
    name: 'list_issues',
    description: 'List open issues in the repository.',
    label: (_) => 'List issues',
    run: (_) async {
      final issues = await gh.issues(repo);
      if (issues.isEmpty) return 'No open issues.';
      return issues
          .map((i) => '#${i.number} ${i.title} [${i.labels.join(', ')}] by @${i.author.login}')
          .join('\n');
    },
  ),
  _Fn(
    name: 'get_issue',
    description: 'Read an issue or pull request conversation by number, including comments.',
    parameters: schema({'number': integer('Issue number.')}, required: ['number']),
    label: (i) => 'Read issue #${i['number']}',
    run: (input) async {
      final n = input.needInt('number');
      final issue = await gh.issue(repo, n);
      final comments = await gh.issueComments(repo, n);
      final out = StringBuffer('#${issue.number} ${issue.title}\n')
        ..writeln('State: ${issue.open ? 'open' : 'closed'} · by @${issue.author.login}')
        ..writeln('Labels: ${issue.labels.join(', ')}\n')
        ..writeln(issue.body.isEmpty ? '(no description)' : issue.body);
      for (final c in comments) {
        out.writeln('\n--- @${c.author.login}:\n${c.body}');
      }
      return out.toString();
    },
  ),
  _Fn(
    name: 'list_pull_requests',
    description: 'List open pull requests.',
    label: (_) => 'List pull requests',
    run: (_) async {
      final prs = await gh.pulls(repo);
      if (prs.isEmpty) return 'No open pull requests.';
      return prs
          .map((p) => '#${p.number} ${p.title} (${p.headRef} → ${p.baseRef}) by @${p.author.login}')
          .join('\n');
    },
  ),
  _Fn(
    name: 'get_pull_request_diff',
    description: 'Get a pull request description and its per-file patches.',
    parameters: schema({'number': integer('Pull request number.')}, required: ['number']),
    label: (i) => 'Read PR #${i['number']} diff',
    run: (input) async {
      final n = input.needInt('number');
      final pr = await gh.pull(repo, n);
      final files = await gh.pullFiles(repo, n);
      final out = StringBuffer('#${pr.number} ${pr.title}\n${pr.headRef} → ${pr.baseRef}\n\n${pr.body}\n');
      for (final f in files) {
        out.writeln('\n=== ${f.path} (${f.status}, +${f.additions} -${f.deletions})');
        out.writeln(f.patch ?? '(binary or too large to display)');
      }
      return out.toString();
    },
  ),
  _Fn(
    name: 'list_ci_runs',
    description: 'List recent GitHub Actions workflow runs with their status.',
    parameters: schema({'branch': str('Only runs for this branch.')}),
    label: (_) => 'List CI runs',
    run: (input) async {
      final runs = await gh.runs(repo, branch: input.opt('branch'), perPage: 15);
      if (runs.isEmpty) return 'No workflow runs.';
      return runs
          .map((r) => 'run ${r.id}: ${r.name} #${r.runNumber} — ${r.status.name} on ${r.branch} (${r.event}) “${r.title}”')
          .join('\n');
    },
  ),
  _Fn(
    name: 'get_ci_failure_logs',
    description:
        'Fetch logs for the failed jobs of a workflow run (tail of each log). '
        'Use this to diagnose CI failures.',
    parameters: schema({'run_id': integer('Workflow run id.')}, required: ['run_id']),
    label: (i) => 'Read CI logs for run ${i['run_id']}',
    run: (input) async {
      final runId = input.needInt('run_id');
      final jobs = await gh.jobs(repo, runId);
      final failed = jobs.where((j) => j.status == RunStatus.failure).toList();
      if (failed.isEmpty) return 'No failed jobs in run $runId. Jobs: ${jobs.map((j) => '${j.name}=${j.status.name}').join(', ')}';
      final out = StringBuffer();
      for (final job in failed.take(3)) {
        final log = await gh.jobLog(repo, job.id);
        final lines = log.split('\n');
        final tail = lines.length > 250 ? lines.sublist(lines.length - 250) : lines;
        out
          ..writeln('=== Job "${job.name}" failed at step: ${job.steps.where((s) => s.status == RunStatus.failure).map((s) => s.name).join(', ')}')
          ..writeln(tail.join('\n'));
      }
      return out.toString();
    },
  ),
  _Fn(
    name: 'recent_commits',
    description: 'List recent commits on a branch.',
    parameters: schema({'branch': str('Branch name; defaults to the default branch.')}),
    label: (_) => 'Read commit history',
    run: (input) async {
      final commits = await gh.commits(repo, branch: input.opt('branch'), perPage: 20);
      return commits.map((c) => '${c.shortSha} ${c.headline} — ${c.authorName}').join('\n');
    },
  ),
  _Fn(
    name: 'post_comment',
    description: 'Post a comment on an issue or pull request. The user must approve it first.',
    parameters: schema({
      'number': integer('Issue or PR number.'),
      'body': str('Markdown comment body.'),
    }, required: ['number', 'body']),
    risk: ToolRisk.live,
    label: (i) => 'Comment on #${i['number']}',
    run: (input) async {
      await gh.comment(repo, input.needInt('number'), input.need('body'));
      return 'Comment posted.';
    },
  ),
];

class _Fn extends AgentTool {
  _Fn({
    required this.name,
    required this.description,
    required this._run,
    required this._label,
    Map<String, Object?>? parameters,
    this.risk = ToolRisk.read,
  }) : parameters = parameters ?? schema({});

  @override
  final String name;
  @override
  final String description;
  @override
  final Map<String, Object?> parameters;
  @override
  final ToolRisk risk;
  final Future<String> Function(Map<String, Object?>) _run;
  final String Function(Map<String, Object?>) _label;

  @override
  String label(Map<String, Object?> input) => _label(input);

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async => ToolOutput(await _run(input));
}

/// Builds a tool from closures — handy for small one-off capabilities.
AgentTool fnTool({
  required String name,
  required String description,
  required Future<String> Function(Map<String, Object?>) run,
  required String Function(Map<String, Object?>) label,
  Map<String, Object?>? parameters,
  ToolRisk risk = ToolRisk.read,
}) => _Fn(
  name: name,
  description: description,
  run: run,
  label: label,
  parameters: parameters,
  risk: risk,
);
