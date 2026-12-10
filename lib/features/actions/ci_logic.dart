/// Pure CI helpers: log cleaning, error finding, excerpting for the AI
/// diagnosis and run-health aggregation. No Flutter imports, so it's unit
/// testable.
library;

import '../../github/models.dart';

// ── Log cleaning ──────────────────────────────────────────────────────────

final _ansi = RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])');
final _timestamp = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z ?');
final _errorLine = RegExp(r'error|failed|exception', caseSensitive: false);

/// Removes ANSI colour / cursor escape sequences.
String stripAnsi(String s) => s.replaceAll(_ansi, '');

/// Removes the ISO-8601 timestamp GitHub prefixes to every log line.
String stripTimestamp(String line) => line.replaceFirst(_timestamp, '');

/// Turns a raw GitHub job log into display lines: normalises newlines,
/// strips ANSI codes and the BOM, optionally strips timestamps, and renders
/// the `##[group]` / `##[error]` workflow commands readably.
List<String> cleanLog(String raw, {bool stripTimestamps = true}) {
  var text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (text.startsWith('﻿')) text = text.substring(1);
  if (text.endsWith('\n')) text = text.substring(0, text.length - 1);
  if (text.isEmpty) return const [];
  final out = <String>[];
  for (final rawLine in text.split('\n')) {
    var line = stripAnsi(rawLine);
    String prefix = '';
    final ts = _timestamp.firstMatch(line);
    if (ts != null) {
      if (!stripTimestamps) prefix = ts[0]!;
      line = line.substring(ts.end);
    }
    if (line.startsWith('##[endgroup]')) continue;
    line = _command(line);
    out.add('$prefix$line');
  }
  return out;
}

String _command(String line) {
  if (!line.startsWith('##[')) return line;
  final close = line.indexOf(']');
  if (close < 0) return line;
  final cmd = line.substring(3, close);
  final rest = line.substring(close + 1);
  return switch (cmd) {
    'group' => '▸ $rest',
    'error' => 'Error: $rest',
    'warning' => 'Warning: $rest',
    'notice' => 'Notice: $rest',
    'debug' => 'Debug: $rest',
    'command' => '\$ $rest',
    _ => line,
  };
}

/// Whether a line looks like an error (error / failed / exception).
bool isErrorLine(String line) => _errorLine.hasMatch(line);

/// Indexes of every error-looking line.
List<int> errorLines(List<String> lines) => [
  for (var i = 0; i < lines.length; i++)
    if (isErrorLine(lines[i])) i,
];

/// Index of the first error-looking line, or null.
int? firstErrorLine(List<String> lines) {
  for (var i = 0; i < lines.length; i++) {
    if (isErrorLine(lines[i])) return i;
  }
  return null;
}

/// Lines containing [query] (case-insensitive).
List<int> searchLines(List<String> lines, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  return [
    for (var i = 0; i < lines.length; i++)
      if (lines[i].toLowerCase().contains(q)) i,
  ];
}

// ── AI diagnosis excerpts ─────────────────────────────────────────────────

class LogExcerpt {
  const LogExcerpt(this.text, {required this.truncated});

  final String text;
  final bool truncated;
}

const _maxLineChars = 400;

/// Picks the most relevant parts of [lines] within [budget] chars: the tail
/// of the log first, then windows of [context] lines around error lines,
/// in order of appearance. Gaps are marked so the model knows lines were cut.
LogExcerpt excerptLog(List<String> lines, {required int budget, int context = 6, int tail = 60}) {
  String clip(String l) => l.length > _maxLineChars ? '${l.substring(0, _maxLineChars)}…' : l;
  final whole = lines.map(clip).join('\n');
  final clipped = lines.any((l) => l.length > _maxLineChars);
  if (whole.length <= budget) return LogExcerpt(whole, truncated: clipped);

  final n = lines.length;
  final keep = List<bool>.filled(n, false);
  var used = 0;

  // 1. The tail (where the job actually died), capped at half the budget.
  for (var i = n - 1; i >= 0 && i >= n - tail; i--) {
    final cost = clip(lines[i]).length + 1;
    if (used + cost > budget ~/ 2) break;
    keep[i] = true;
    used += cost;
  }

  // 2. Windows around error lines, in order of appearance (the first error
  //    is usually the root cause). Windows that don't fit are skipped;
  //    later, smaller ones still might.
  for (final e in errorLines(lines)) {
    final start = e - context < 0 ? 0 : e - context;
    final end = e + context + 1 > n ? n : e + context + 1;
    var cost = 0;
    for (var i = start; i < end; i++) {
      if (!keep[i]) cost += clip(lines[i]).length + 1;
    }
    if (used + cost > budget) continue;
    for (var i = start; i < end; i++) {
      keep[i] = true;
    }
    used += cost;
  }

  final buf = StringBuffer();
  var skipped = 0;
  for (var i = 0; i < n; i++) {
    if (!keep[i]) {
      skipped++;
      continue;
    }
    if (skipped > 0) {
      buf.writeln('… [$skipped lines omitted] …');
      skipped = 0;
    }
    buf.writeln(clip(lines[i]));
  }
  if (skipped > 0) buf.writeln('… [$skipped lines omitted] …');
  return LogExcerpt(buf.toString().trimRight(), truncated: true);
}

/// Builds the excerpt sent to the model for a set of failed job logs,
/// splitting [maxChars] evenly between jobs.
LogExcerpt buildDiagnosisContext(Map<String, List<String>> jobLogs, {int maxChars = 40000}) {
  if (jobLogs.isEmpty) return const LogExcerpt('', truncated: false);
  final per = maxChars ~/ jobLogs.length;
  final buf = StringBuffer();
  var truncated = false;
  for (final e in jobLogs.entries) {
    final ex = excerptLog(e.value, budget: per - e.key.length - 40);
    truncated |= ex.truncated;
    buf
      ..writeln('===== JOB: ${e.key} =====')
      ..writeln(ex.text.isEmpty ? '(empty log)' : ex.text)
      ..writeln();
  }
  return LogExcerpt(buf.toString().trimRight(), truncated: truncated);
}

const diagnosisSystemPrompt =
    'You are a senior CI/CD engineer. You diagnose failing GitHub Actions runs from '
    'log excerpts. Be specific and concise; never invent log lines.';

String diagnosisPrompt({
  required WorkflowRun run,
  required RepoRef repo,
  required LogExcerpt context,
  required List<Job> failedJobs,
}) {
  final steps = [
    for (final j in failedJobs)
      for (final s in j.steps)
        if (s.status == RunStatus.failure) '- ${j.name} › ${s.name}',
  ];
  return '''
GitHub Actions run #${run.runNumber} of workflow "${run.name}" failed in ${repo.fullName}.
Branch: ${run.branch} · commit ${run.headSha.length > 7 ? run.headSha.substring(0, 7) : run.headSha} · trigger: ${run.event}
Run title: ${run.title}
${steps.isEmpty ? '' : 'Failed steps:\n${steps.join('\n')}\n'}
Log excerpts${context.truncated ? ' (truncated — only the tail and regions around error lines are included)' : ''}:
```
${context.text}
```

Respond in markdown with exactly these sections:
## Root cause
One or two sentences naming the actual cause (not just the symptom).
## Evidence
The few log lines that prove it, in a code block.
## Fix
A concrete fix: the file(s) / config to change and how, with a code snippet if useful. Mention if it looks flaky or infrastructure-related instead.
''';
}

// ── Health ────────────────────────────────────────────────────────────────

enum RunFilter { all, failing, branch }

List<WorkflowRun> filterRuns(List<WorkflowRun> runs, RunFilter filter, {String? branch}) =>
    switch (filter) {
      RunFilter.all => runs,
      RunFilter.failing => [for (final r in runs) if (r.status == RunStatus.failure) r],
      RunFilter.branch => [for (final r in runs) if (r.branch == branch) r],
    };

bool isActive(RunStatus s) => s == RunStatus.running || s == RunStatus.queued;

class RunHealth {
  const RunHealth({required this.recent, required this.successRate, required this.latestByWorkflow});

  /// Up to N most recent runs, newest first.
  final List<WorkflowRun> recent;

  /// Successes over decisive (success + failure) runs, 0–1; null if none.
  final double? successRate;

  /// Latest run of each workflow, ordered by recency.
  final List<WorkflowRun> latestByWorkflow;

  factory RunHealth.from(List<WorkflowRun> runs, {int window = 20}) {
    final recent = runs.take(window).toList();
    final ok = recent.where((r) => r.status == RunStatus.success).length;
    final bad = recent.where((r) => r.status == RunStatus.failure).length;
    final seen = <String>{};
    return RunHealth(
      recent: recent,
      successRate: ok + bad == 0 ? null : ok / (ok + bad),
      latestByWorkflow: [
        for (final r in runs)
          if (seen.add(r.name)) r,
      ],
    );
  }
}

Duration? jobDuration(Job j, {DateTime? now}) {
  if (j.startedAt == null) return null;
  return (j.completedAt ?? now ?? DateTime.now()).difference(j.startedAt!);
}
