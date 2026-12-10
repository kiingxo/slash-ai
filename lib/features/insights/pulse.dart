/// Repo pulse: gathers GitHub activity for a time window and aggregates it.
/// Pure Dart (no Flutter), so it's unit testable with a fake HTTP client.
library;

import '../../github/github_client.dart';
import '../../github/models.dart';

enum PulseWindow {
  day('24h', 'last 24 hours', Duration(hours: 24)),
  week('7d', 'last 7 days', Duration(days: 7)),
  month('30d', 'last 30 days', Duration(days: 30));

  const PulseWindow(this.label, this.description, this.duration);

  final String label;
  final String description;
  final Duration duration;

  /// Hourly buckets for 24h, daily otherwise.
  bool get hourly => this == PulseWindow.day;
  int get buckets => hourly ? 24 : duration.inDays;
}

/// Search / list endpoints return at most this many items per call.
const pulsePageSize = 100;

/// Everything gathered for one (repo, window). Each source fails on its own:
/// its error lands in [errors] and its list stays empty.
class PulseData {
  const PulseData({
    required this.repo,
    required this.window,
    required this.since,
    required this.generatedAt,
    this.commits = const [],
    this.prsOpened = const [],
    this.prsMerged = const [],
    this.issuesOpened = const [],
    this.issuesClosed = const [],
    this.runs = const [],
    this.releases = const [],
    this.errors = const {},
  });

  final RepoRef repo;
  final PulseWindow window;
  final DateTime since;
  final DateTime generatedAt;
  final List<Commit> commits;
  final List<Issue> prsOpened;
  final List<Issue> prsMerged;
  final List<Issue> issuesOpened;
  final List<Issue> issuesClosed;
  final List<WorkflowRun> runs;
  final List<Release> releases;

  /// Source name → error message.
  final Map<String, String> errors;

  bool capped(List<Object> l) => l.length >= pulsePageSize;
}

/// GitHub search date qualifier (UTC, second precision).
String searchDate(DateTime t) {
  final u = t.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${u.year}-${two(u.month)}-${two(u.day)}T${two(u.hour)}:${two(u.minute)}:${two(u.second)}Z';
}

/// Fetches every source in parallel; never throws for a single source.
Future<PulseData> gatherPulse(GitHubClient gh, RepoRef repo, PulseWindow window, {DateTime? now}) async {
  final at = now ?? DateTime.now();
  final since = at.subtract(window.duration);
  final q = 'repo:${repo.fullName}';
  final d = searchDate(since);
  final errors = <String, String>{};

  Future<List<T>> guard<T>(String name, Future<List<T>> Function() f) async {
    try {
      return await f();
    } on Object catch (e) {
      errors[name] = '$e';
      return <T>[];
    }
  }

  final commits = guard('commits', () => gh.commits(repo, since: since, perPage: pulsePageSize));
  final prsOpened = guard('pull requests', () => gh.searchIssues('$q is:pr created:>=$d', perPage: pulsePageSize));
  final prsMerged = guard('merged pull requests', () => gh.searchIssues('$q is:pr is:merged merged:>=$d', perPage: pulsePageSize));
  final issuesOpened = guard('issues', () => gh.searchIssues('$q is:issue created:>=$d', perPage: pulsePageSize));
  final issuesClosed = guard('closed issues', () => gh.searchIssues('$q is:issue is:closed closed:>=$d', perPage: pulsePageSize));
  final runs = guard('workflow runs', () async {
    final all = await gh.runs(repo, perPage: pulsePageSize);
    return [for (final r in all) if (r.createdAt == null || !r.createdAt!.isBefore(since)) r];
  });
  final releases = guard('releases', () async {
    final all = await gh.releases(repo);
    return [for (final r in all) if (r.publishedAt != null && !r.publishedAt!.isBefore(since)) r];
  });

  return PulseData(
    repo: repo,
    window: window,
    since: since,
    generatedAt: at,
    commits: await commits,
    prsOpened: await prsOpened,
    prsMerged: await prsMerged,
    issuesOpened: await issuesOpened,
    issuesClosed: await issuesClosed,
    runs: await runs,
    releases: await releases,
    errors: errors,
  );
}

class Contributor {
  const Contributor({required this.name, required this.commits, this.login, this.avatarUrl});

  final String name;
  final String? login;
  final String? avatarUrl;
  final int commits;
}

enum PulseEventKind { release, merged, ciFailure, issueOpened, prOpened }

class PulseEvent {
  const PulseEvent({required this.kind, required this.title, required this.subtitle, this.time, this.url});

  final PulseEventKind kind;
  final String title;
  final String subtitle;
  final DateTime? time;
  final String? url;
}

/// Derived numbers for the dashboard, PDF and AI digest.
class PulseStats {
  const PulseStats({
    required this.commitBuckets,
    required this.bucketStarts,
    required this.contributors,
    required this.ciSuccessRate,
    required this.ciSucceeded,
    required this.ciFailed,
    required this.failingWorkflows,
    required this.timeline,
  });

  final List<int> commitBuckets;
  final List<DateTime> bucketStarts;
  final List<Contributor> contributors;

  /// 0–1 over decisive runs; null when there were none.
  final double? ciSuccessRate;
  final int ciSucceeded;
  final int ciFailed;

  /// Workflow name → failed run count, most failures first.
  final Map<String, int> failingWorkflows;
  final List<PulseEvent> timeline;

  factory PulseStats.from(PulseData d) {
    final w = d.window;
    final end = d.generatedAt;
    final step = w.hourly ? const Duration(hours: 1) : const Duration(days: 1);
    // Align bucket boundaries to whole hours / local midnights so labels
    // read naturally; the last bucket contains "now".
    final lastStart = w.hourly ? DateTime(end.year, end.month, end.day, end.hour) : DateTime(end.year, end.month, end.day);
    final starts = [
      for (var i = w.buckets - 1; i >= 0; i--)
        w.hourly ? lastStart.subtract(step * i) : DateTime(lastStart.year, lastStart.month, lastStart.day - i),
    ];
    final buckets = List<int>.filled(starts.length, 0);
    for (final c in d.commits) {
      final t = c.date;
      if (t == null || t.isBefore(starts.first) || t.isAfter(end)) continue;
      var idx = starts.length - 1;
      while (idx > 0 && t.isBefore(starts[idx])) {
        idx--;
      }
      buckets[idx]++;
    }

    final byAuthor = <String, Contributor>{};
    for (final c in d.commits) {
      final key = c.author?.login ?? c.authorName;
      if (key.isEmpty) continue;
      final prev = byAuthor[key];
      byAuthor[key] = Contributor(
        name: c.author?.login ?? c.authorName,
        login: c.author?.login,
        avatarUrl: c.author?.avatarUrl,
        commits: (prev?.commits ?? 0) + 1,
      );
    }
    final contributors = byAuthor.values.toList()
      ..sort((a, b) => b.commits != a.commits ? b.commits.compareTo(a.commits) : a.name.compareTo(b.name));

    final ok = d.runs.where((r) => r.status == RunStatus.success).length;
    final bad = d.runs.where((r) => r.status == RunStatus.failure).length;
    final failing = <String, int>{};
    for (final r in d.runs) {
      if (r.status == RunStatus.failure) failing[r.name] = (failing[r.name] ?? 0) + 1;
    }
    final failingSorted = Map.fromEntries(failing.entries.toList()..sort((a, b) => b.value.compareTo(a.value)));

    // Latest failure per workflow keeps the timeline from drowning in CI.
    final seenFail = <String>{};
    final events = <PulseEvent>[
      for (final r in d.releases)
        PulseEvent(kind: PulseEventKind.release, title: r.name.isEmpty ? r.tag : r.name, subtitle: 'Released ${r.tag}', time: r.publishedAt),
      for (final pr in d.prsMerged)
        PulseEvent(kind: PulseEventKind.merged, title: pr.title, subtitle: 'PR #${pr.number} merged · ${pr.author.login}', time: pr.updatedAt, url: pr.htmlUrl),
      for (final r in d.runs)
        if (r.status == RunStatus.failure && seenFail.add(r.name))
          PulseEvent(kind: PulseEventKind.ciFailure, title: '${r.name} failed', subtitle: '#${r.runNumber} on ${r.branch}', time: r.createdAt, url: r.htmlUrl),
      for (final i in d.issuesOpened)
        PulseEvent(kind: PulseEventKind.issueOpened, title: i.title, subtitle: 'Issue #${i.number} opened · ${i.author.login}', time: i.updatedAt, url: i.htmlUrl),
    ]..sort((a, b) => (b.time ?? DateTime(0)).compareTo(a.time ?? DateTime(0)));

    return PulseStats(
      commitBuckets: buckets,
      bucketStarts: starts,
      contributors: contributors,
      ciSuccessRate: ok + bad == 0 ? null : ok / (ok + bad),
      ciSucceeded: ok,
      ciFailed: bad,
      failingWorkflows: failingSorted,
      timeline: events.take(25).toList(),
    );
  }
}

String _count(PulseData d, List<Object> l) => d.capped(l) ? '${l.length}+' : '${l.length}';

/// Compact text summary of the pulse for the LLM.
String pulseDigestPrompt(PulseData d, PulseStats s) {
  final b = StringBuffer()
    ..writeln('Repository: ${d.repo.fullName}')
    ..writeln('Window: ${d.window.description} (since ${searchDate(d.since)})')
    ..writeln()
    ..writeln('Commits: ${_count(d, d.commits)}')
    ..writeln('PRs opened: ${_count(d, d.prsOpened)}, merged: ${_count(d, d.prsMerged)}')
    ..writeln('Issues opened: ${_count(d, d.issuesOpened)}, closed: ${_count(d, d.issuesClosed)}')
    ..writeln(
      'CI: ${d.runs.length} runs, ${s.ciSucceeded} succeeded, ${s.ciFailed} failed'
      '${s.ciSuccessRate == null ? '' : ' (${(s.ciSuccessRate! * 100).round()}% success)'}',
    )
    ..writeln('Commits per ${d.window.hourly ? 'hour' : 'day'} (oldest→newest): ${s.commitBuckets.join(',')}');
  if (s.failingWorkflows.isNotEmpty) {
    b.writeln('Failing workflows: ${s.failingWorkflows.entries.map((e) => '${e.key} ×${e.value}').join(', ')}');
  }
  if (s.contributors.isNotEmpty) {
    b.writeln('Top contributors: ${s.contributors.take(8).map((c) => '${c.name} (${c.commits})').join(', ')}');
  }
  if (d.releases.isNotEmpty) {
    b.writeln('Releases: ${d.releases.map((r) => r.tag).join(', ')}');
  }
  void list(String title, Iterable<String> items) {
    final l = items.take(15).toList();
    if (l.isEmpty) return;
    b
      ..writeln()
      ..writeln('$title:');
    for (final i in l) {
      b.writeln('- $i');
    }
  }

  list('Merged PRs', d.prsMerged.map((p) => '#${p.number} ${p.title} (${p.author.login})'));
  list('Open PRs created in window', d.prsOpened.where((p) => p.open).map((p) => '#${p.number} ${p.title}'));
  list('New issues', d.issuesOpened.map((i) => '#${i.number} ${i.title}${i.labels.isEmpty ? '' : ' [${i.labels.join(', ')}]'}'));
  list('Recent commit headlines', d.commits.map((c) => c.headline));
  if (d.errors.isNotEmpty) {
    b
      ..writeln()
      ..writeln('Unavailable data: ${d.errors.keys.join(', ')}');
  }
  return b.toString();
}

const pulseDigestSystem =
    'You are a staff engineer writing a crisp weekly-style engineering pulse for a team lead. '
    'Use only the data given; do not invent numbers or names.';

String pulseDigestInstructions(PulseData d) => '''
Write an "engineering pulse" for ${d.repo.fullName} covering the ${d.window.description}.
Respond in markdown with these sections, each 2–5 short bullets:
## Highlights
## Risks
## Suggested next actions
Keep it under 250 words. Reference PR/issue numbers where relevant.
''';
