import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/llm.dart';
import '../../github/github_client.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import 'ci_logic.dart';

/// GitHub errors are rarely transient; surface them immediately instead of
/// Riverpod's default exponential retry.
Duration? _noRetry(int _, Object _) => null;

typedef RunKey = ({RepoRef repo, int runId});
typedef JobKey = ({RepoRef repo, int jobId});

final runsProvider = FutureProvider.autoDispose.family<List<WorkflowRun>, RepoRef>(
  (ref, repo) => requireGitHub(ref).runs(repo, perPage: 50),
  retry: _noRetry,
);

final runProvider = FutureProvider.autoDispose.family<WorkflowRun, RunKey>(
  (ref, k) => requireGitHub(ref).run(k.repo, k.runId),
  retry: _noRetry,
);

final jobsProvider = FutureProvider.autoDispose.family<List<Job>, RunKey>(
  (ref, k) => requireGitHub(ref).jobs(k.repo, k.runId),
  retry: _noRetry,
);

final jobLogProvider = FutureProvider.autoDispose.family<String, JobKey>(
  (ref, k) => requireGitHub(ref).jobLog(k.repo, k.jobId),
  retry: _noRetry,
);

final workflowsProvider = FutureProvider.autoDispose.family<List<Workflow>, RepoRef>(
  (ref, repo) => requireGitHub(ref).workflows(repo),
  retry: _noRetry,
);

/// A finished AI diagnosis of a failed run.
class Diagnosis {
  const Diagnosis({
    required this.markdown,
    required this.jobs,
    required this.chars,
    required this.truncated,
    required this.at,
    this.skipped = const [],
  });

  final String markdown;

  /// Names of the jobs whose logs were analysed.
  final List<String> jobs;

  /// Jobs whose log couldn't be fetched.
  final List<String> skipped;
  final int chars;
  final bool truncated;
  final DateTime at;
}

/// In-memory cache of diagnoses, keyed by run, so navigating away and back
/// keeps the answer.
class DiagnosisCache extends Notifier<Map<RunKey, Diagnosis>> {
  @override
  Map<RunKey, Diagnosis> build() => const {};

  void put(RunKey key, Diagnosis d) => state = {...state, key: d};

  void clear(RunKey key) => state = {...state}..remove(key);
}

final diagnosisCacheProvider =
    NotifierProvider<DiagnosisCache, Map<RunKey, Diagnosis>>(DiagnosisCache.new);

/// Fetches the failed jobs' logs, excerpts them and asks the model for a
/// root cause, evidence and fix.
Future<Diagnosis> diagnoseRun({
  required GitHubClient gh,
  required LlmClient llm,
  required RepoRef repo,
  required WorkflowRun run,
  required List<Job> jobs,
}) async {
  var failed = [for (final j in jobs) if (j.status == RunStatus.failure) j];
  if (failed.isEmpty) failed = jobs;
  if (failed.isEmpty) throw StateError('This run has no jobs to analyse.');

  final logs = await Future.wait(failed.map((j) async {
    try {
      return (job: j, log: await gh.jobLog(repo, j.id));
    } on Object {
      return (job: j, log: null);
    }
  }));
  final ok = {
    for (final l in logs)
      if (l.log != null) l.job.name: cleanLog(l.log!),
  };
  if (ok.isEmpty) {
    throw StateError('Couldn’t download any job logs (they may have expired).');
  }
  final context = buildDiagnosisContext(ok);
  final answer = await llm.ask(
    diagnosisPrompt(run: run, repo: repo, context: context, failedJobs: failed),
    system: diagnosisSystemPrompt,
    maxTokens: 4000,
  );
  return Diagnosis(
    markdown: answer.trim(),
    jobs: ok.keys.toList(),
    skipped: [for (final l in logs) if (l.log == null) l.job.name],
    chars: context.text.length,
    truncated: context.truncated,
    at: DateTime.now(),
  );
}
