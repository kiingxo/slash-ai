/// GitHub REST resources used across Slash.
library;

Map<String, Object?> _m(Object? v) =>
    v is Map ? v.cast<String, Object?>() : const {};
List<Object?> _l(Object? v) => v is List ? v : const [];
String _s(Object? v) => v == null ? '' : '$v';
int _i(Object? v) => v is num ? v.toInt() : 0;
DateTime? _d(Object? v) => v is String ? DateTime.tryParse(v)?.toLocal() : null;

class GhUser {
  const GhUser({required this.login, this.name, this.avatarUrl});

  final String login;
  final String? name;
  final String? avatarUrl;

  String get display => (name == null || name!.isEmpty) ? login : name!;

  factory GhUser.fromJson(Object? json) {
    final j = _m(json);
    return GhUser(
      login: _s(j['login']),
      name: j['name'] as String?,
      avatarUrl: j['avatar_url'] as String?,
    );
  }

  Map<String, Object?> toJson() => {
    'login': login,
    'name': name,
    'avatar_url': avatarUrl,
  };
}

/// "owner/name" handle for a repository.
class RepoRef {
  const RepoRef(this.owner, this.name);

  factory RepoRef.parse(String fullName) {
    final parts = fullName.split('/');
    if (parts.length != 2 || parts.any((p) => p.isEmpty)) {
      throw FormatException('Expected owner/name, got "$fullName"');
    }
    return RepoRef(parts[0], parts[1]);
  }

  final String owner;
  final String name;

  String get fullName => '$owner/$name';
  String get path => 'repos/$owner/$name';

  @override
  bool operator ==(Object other) =>
      other is RepoRef && other.owner == owner && other.name == name;

  @override
  int get hashCode => Object.hash(owner, name);

  @override
  String toString() => fullName;
}

class Repo {
  const Repo({
    required this.ref,
    required this.defaultBranch,
    this.description,
    this.language,
    this.isPrivate = false,
    this.stars = 0,
    this.openIssues = 0,
    this.pushedAt,
    this.htmlUrl,
  });

  final RepoRef ref;
  final String defaultBranch;
  final String? description;
  final String? language;
  final bool isPrivate;
  final int stars;
  final int openIssues;
  final DateTime? pushedAt;
  final String? htmlUrl;

  factory Repo.fromJson(Object? json) {
    final j = _m(json);
    return Repo(
      ref: RepoRef.parse(_s(j['full_name'])),
      defaultBranch: _s(j['default_branch']).isEmpty ? 'main' : _s(j['default_branch']),
      description: j['description'] as String?,
      language: j['language'] as String?,
      isPrivate: j['private'] == true,
      stars: _i(j['stargazers_count']),
      openIssues: _i(j['open_issues_count']),
      pushedAt: _d(j['pushed_at']),
      htmlUrl: j['html_url'] as String?,
    );
  }

  Map<String, Object?> toJson() => {
    'full_name': ref.fullName,
    'default_branch': defaultBranch,
    'description': description,
    'language': language,
    'private': isPrivate,
    'stargazers_count': stars,
    'open_issues_count': openIssues,
    'pushed_at': pushedAt?.toUtc().toIso8601String(),
    'html_url': htmlUrl,
  };
}

class TreeEntry {
  const TreeEntry({
    required this.path,
    required this.type,
    required this.sha,
    this.size = 0,
  });

  final String path;

  /// `blob` (file) or `tree` (directory).
  final String type;
  final String sha;
  final int size;

  bool get isFile => type == 'blob';
  String get name => path.split('/').last;

  factory TreeEntry.fromJson(Object? json) {
    final j = _m(json);
    return TreeEntry(
      path: _s(j['path']),
      type: _s(j['type']),
      sha: _s(j['sha']),
      size: _i(j['size']),
    );
  }
}

class RepoTree {
  const RepoTree({
    required this.commitSha,
    required this.entries,
    this.truncated = false,
  });

  final String commitSha;
  final List<TreeEntry> entries;
  final bool truncated;

  Iterable<TreeEntry> get files => entries.where((e) => e.isFile);

  /// Immediate children of [dir] ('' for the root), directories first.
  List<TreeEntry> children(String dir) {
    final prefix = dir.isEmpty ? '' : '$dir/';
    final kids = entries.where((e) {
      if (!e.path.startsWith(prefix) || e.path == dir) return false;
      return !e.path.substring(prefix.length).contains('/');
    }).toList();
    kids.sort((a, b) {
      if (a.isFile != b.isFile) return a.isFile ? 1 : -1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return kids;
  }
}

enum PrState { open, closed, merged, draft }

class PullRequest {
  const PullRequest({
    required this.repo,
    required this.number,
    required this.title,
    required this.author,
    required this.state,
    this.body = '',
    this.headRef = '',
    this.baseRef = '',
    this.headSha = '',
    this.updatedAt,
    this.additions = 0,
    this.deletions = 0,
    this.changedFiles = 0,
    this.comments = 0,
    this.mergeable,
    this.htmlUrl,
    this.labels = const [],
    this.requestedReviewers = const [],
  });

  final RepoRef repo;
  final int number;
  final String title;
  final GhUser author;
  final PrState state;
  final String body;
  final String headRef;
  final String baseRef;
  final String headSha;
  final DateTime? updatedAt;
  final int additions;
  final int deletions;
  final int changedFiles;
  final int comments;
  final bool? mergeable;
  final String? htmlUrl;
  final List<String> labels;
  final List<String> requestedReviewers;

  factory PullRequest.fromJson(Object? json, {RepoRef? repo}) {
    final j = _m(json);
    final merged = j['merged_at'] != null || j['merged'] == true;
    final draft = j['draft'] == true;
    final open = j['state'] == 'open';
    return PullRequest(
      repo: repo ?? _repoFromUrls(j),
      number: _i(j['number']),
      title: _s(j['title']),
      author: GhUser.fromJson(j['user']),
      state: merged
          ? PrState.merged
          : !open
          ? PrState.closed
          : draft
          ? PrState.draft
          : PrState.open,
      body: _s(j['body']),
      headRef: _s(_m(j['head'])['ref']),
      baseRef: _s(_m(j['base'])['ref']),
      headSha: _s(_m(j['head'])['sha']),
      updatedAt: _d(j['updated_at']),
      additions: _i(j['additions']),
      deletions: _i(j['deletions']),
      changedFiles: _i(j['changed_files']),
      comments: _i(j['comments']) + _i(j['review_comments']),
      mergeable: j['mergeable'] as bool?,
      htmlUrl: j['html_url'] as String?,
      labels: [for (final l in _l(j['labels'])) _s(_m(l)['name'])],
      requestedReviewers: [
        for (final r in _l(j['requested_reviewers'])) _s(_m(r)['login']),
      ],
    );
  }
}

/// Search results only carry `repository_url`; recover owner/name from it.
RepoRef _repoFromUrls(Map<String, Object?> j) {
  final url = _s(j['repository_url']).isNotEmpty
      ? _s(j['repository_url'])
      : _s(_m(_m(j['base'])['repo'])['url']);
  final parts = Uri.tryParse(url)?.pathSegments ?? const [];
  if (parts.length >= 3) return RepoRef(parts[parts.length - 2], parts.last);
  return const RepoRef('unknown', 'unknown');
}

class PrFile {
  const PrFile({
    required this.path,
    required this.status,
    this.additions = 0,
    this.deletions = 0,
    this.patch,
  });

  final String path;
  final String status;
  final int additions;
  final int deletions;
  final String? patch;

  factory PrFile.fromJson(Object? json) {
    final j = _m(json);
    return PrFile(
      path: _s(j['filename']),
      status: _s(j['status']),
      additions: _i(j['additions']),
      deletions: _i(j['deletions']),
      patch: j['patch'] as String?,
    );
  }
}

class Issue {
  const Issue({
    required this.repo,
    required this.number,
    required this.title,
    required this.author,
    required this.open,
    this.body = '',
    this.labels = const [],
    this.comments = 0,
    this.updatedAt,
    this.htmlUrl,
    this.isPullRequest = false,
  });

  final RepoRef repo;
  final int number;
  final String title;
  final GhUser author;
  final bool open;
  final String body;
  final List<String> labels;
  final int comments;
  final DateTime? updatedAt;
  final String? htmlUrl;
  final bool isPullRequest;

  factory Issue.fromJson(Object? json, {RepoRef? repo}) {
    final j = _m(json);
    return Issue(
      repo: repo ?? _repoFromUrls(j),
      number: _i(j['number']),
      title: _s(j['title']),
      author: GhUser.fromJson(j['user']),
      open: j['state'] == 'open',
      body: _s(j['body']),
      labels: [for (final l in _l(j['labels'])) _s(_m(l)['name'])],
      comments: _i(j['comments']),
      updatedAt: _d(j['updated_at']),
      htmlUrl: j['html_url'] as String?,
      isPullRequest: j['pull_request'] != null,
    );
  }
}

class Comment {
  const Comment({required this.author, required this.body, this.createdAt});

  final GhUser author;
  final String body;
  final DateTime? createdAt;

  factory Comment.fromJson(Object? json) {
    final j = _m(json);
    return Comment(
      author: GhUser.fromJson(j['user']),
      body: _s(j['body']),
      createdAt: _d(j['created_at'] ?? j['submitted_at']),
    );
  }
}

enum RunStatus { queued, running, success, failure, cancelled, skipped, other }

RunStatus _runStatus(String status, String? conclusion) {
  if (status != 'completed') {
    return status == 'in_progress' ? RunStatus.running : RunStatus.queued;
  }
  return switch (conclusion) {
    'success' => RunStatus.success,
    'failure' || 'timed_out' || 'startup_failure' => RunStatus.failure,
    'cancelled' => RunStatus.cancelled,
    'skipped' || 'neutral' => RunStatus.skipped,
    _ => RunStatus.other,
  };
}

class WorkflowRun {
  const WorkflowRun({
    required this.id,
    required this.name,
    required this.status,
    required this.branch,
    required this.event,
    this.title = '',
    this.runNumber = 0,
    this.actor,
    this.createdAt,
    this.updatedAt,
    this.htmlUrl,
    this.headSha = '',
  });

  final int id;
  final String name;
  final RunStatus status;
  final String branch;
  final String event;
  final String title;
  final int runNumber;
  final GhUser? actor;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final String? htmlUrl;
  final String headSha;

  Duration? get duration => (createdAt == null || updatedAt == null)
      ? null
      : updatedAt!.difference(createdAt!);

  factory WorkflowRun.fromJson(Object? json) {
    final j = _m(json);
    return WorkflowRun(
      id: _i(j['id']),
      name: _s(j['name']),
      status: _runStatus(_s(j['status']), j['conclusion'] as String?),
      branch: _s(j['head_branch']),
      event: _s(j['event']),
      title: _s(j['display_title']),
      runNumber: _i(j['run_number']),
      actor: j['actor'] == null ? null : GhUser.fromJson(j['actor']),
      createdAt: _d(j['run_started_at'] ?? j['created_at']),
      updatedAt: _d(j['updated_at']),
      htmlUrl: j['html_url'] as String?,
      headSha: _s(j['head_sha']),
    );
  }
}

class Job {
  const Job({
    required this.id,
    required this.name,
    required this.status,
    this.steps = const [],
    this.startedAt,
    this.completedAt,
  });

  final int id;
  final String name;
  final RunStatus status;
  final List<JobStep> steps;
  final DateTime? startedAt;
  final DateTime? completedAt;

  factory Job.fromJson(Object? json) {
    final j = _m(json);
    return Job(
      id: _i(j['id']),
      name: _s(j['name']),
      status: _runStatus(_s(j['status']), j['conclusion'] as String?),
      steps: [for (final s in _l(j['steps'])) JobStep.fromJson(s)],
      startedAt: _d(j['started_at']),
      completedAt: _d(j['completed_at']),
    );
  }
}

class JobStep {
  const JobStep({required this.name, required this.status, required this.number});

  final String name;
  final RunStatus status;
  final int number;

  factory JobStep.fromJson(Object? json) {
    final j = _m(json);
    return JobStep(
      name: _s(j['name']),
      status: _runStatus(_s(j['status']), j['conclusion'] as String?),
      number: _i(j['number']),
    );
  }
}

class Workflow {
  const Workflow({required this.id, required this.name, required this.path, required this.state});

  final int id;
  final String name;
  final String path;
  final String state;

  factory Workflow.fromJson(Object? json) {
    final j = _m(json);
    return Workflow(
      id: _i(j['id']),
      name: _s(j['name']),
      path: _s(j['path']),
      state: _s(j['state']),
    );
  }
}

class Notification {
  const Notification({
    required this.id,
    required this.repo,
    required this.title,
    required this.type,
    required this.reason,
    required this.unread,
    this.updatedAt,
    this.apiUrl,
  });

  final String id;
  final RepoRef repo;
  final String title;

  /// PullRequest, Issue, CheckSuite, Release, Discussion…
  final String type;

  /// review_requested, mention, assign, ci_activity…
  final String reason;
  final bool unread;
  final DateTime? updatedAt;
  final String? apiUrl;

  /// Issue / PR number parsed from the subject URL, if any.
  int? get number {
    final last = apiUrl?.split('/').last;
    return last == null ? null : int.tryParse(last);
  }

  factory Notification.fromJson(Object? json) {
    final j = _m(json);
    final subject = _m(j['subject']);
    return Notification(
      id: _s(j['id']),
      repo: RepoRef.parse(_s(_m(j['repository'])['full_name'])),
      title: _s(subject['title']),
      type: _s(subject['type']),
      reason: _s(j['reason']),
      unread: j['unread'] == true,
      updatedAt: _d(j['updated_at']),
      apiUrl: subject['url'] as String?,
    );
  }
}

class Commit {
  const Commit({
    required this.sha,
    required this.message,
    required this.authorName,
    this.author,
    this.date,
  });

  final String sha;
  final String message;
  final String authorName;
  final GhUser? author;
  final DateTime? date;

  String get shortSha => sha.length > 7 ? sha.substring(0, 7) : sha;
  String get headline => message.split('\n').first;

  factory Commit.fromJson(Object? json) {
    final j = _m(json);
    final c = _m(j['commit']);
    final a = _m(c['author']);
    return Commit(
      sha: _s(j['sha']),
      message: _s(c['message']),
      authorName: _s(a['name']),
      author: j['author'] == null ? null : GhUser.fromJson(j['author']),
      date: _d(a['date']),
    );
  }
}

class Release {
  const Release({required this.tag, required this.name, this.publishedAt});

  final String tag;
  final String name;
  final DateTime? publishedAt;

  factory Release.fromJson(Object? json) {
    final j = _m(json);
    return Release(
      tag: _s(j['tag_name']),
      name: _s(j['name']),
      publishedAt: _d(j['published_at']),
    );
  }
}
