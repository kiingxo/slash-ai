import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/net/api_error.dart';
import 'models.dart';

enum ReviewEvent { approve, requestChanges, comment }

enum MergeMethod { merge, squash, rebase }

/// Typed GitHub REST client.
class GitHubClient {
  GitHubClient(this.token, {http.Client? httpClient, this.baseUrl = 'https://api.github.com'})
    : _http = httpClient ?? http.Client();

  final String token;
  final String baseUrl;
  final http.Client _http;

  Map<String, String> _headers([String accept = 'application/vnd.github+json']) => {
    'Authorization': 'Bearer $token',
    'Accept': accept,
    'X-GitHub-Api-Version': '2022-11-28',
  };

  Uri _uri(String path, [Map<String, Object?>? query]) {
    final q = <String, String>{
      for (final e in (query ?? const {}).entries)
        if (e.value != null) e.key: '${e.value}',
    };
    return Uri.parse('$baseUrl/$path').replace(queryParameters: q.isEmpty ? null : q);
  }

  Future<Object?> _send(
    String method,
    String path, {
    Map<String, Object?>? query,
    Object? body,
    String accept = 'application/vnd.github+json',
  }) async {
    final req = http.Request(method, _uri(path, query))..headers.addAll(_headers(accept));
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final res = await http.Response.fromStream(await _http.send(req));
    if (res.statusCode >= 400) {
      throw ApiError.fromResponse(res.statusCode, res.body, service: 'GitHub');
    }
    if (res.body.isEmpty) return null;
    final text = utf8.decode(res.bodyBytes, allowMalformed: true);
    final isJson = accept.contains('json') && !accept.contains('.raw');
    return isJson ? jsonDecode(text) : text;
  }

  Future<Object?> _get(String path, [Map<String, Object?>? query]) =>
      _send('GET', path, query: query);

  List<Object?> _list(Object? v) => v is List ? v : const [];
  Map<String, Object?> _map(Object? v) => v is Map ? v.cast<String, Object?>() : const {};

  // ── Account ────────────────────────────────────────────────────────────

  Future<GhUser> viewer() async => GhUser.fromJson(await _get('user'));

  Future<List<Repo>> repos({int perPage = 100}) async {
    final data = await _get('user/repos', {
      'sort': 'pushed',
      'per_page': perPage,
      'affiliation': 'owner,collaborator,organization_member',
    });
    return [for (final r in _list(data)) Repo.fromJson(r)];
  }

  Future<Repo> repo(RepoRef ref) async => Repo.fromJson(await _get(ref.path));

  Future<List<Notification>> notifications({bool all = false}) async {
    final data = await _get('notifications', {'all': all, 'per_page': 50});
    return [for (final n in _list(data)) Notification.fromJson(n)];
  }

  Future<void> markNotificationRead(String id) =>
      _send('PATCH', 'notifications/threads/$id');

  // ── Code ───────────────────────────────────────────────────────────────

  Future<List<String>> branches(RepoRef ref) async {
    final data = await _get('${ref.path}/branches', {'per_page': 100});
    return [for (final b in _list(data)) '${_map(b)['name']}'];
  }

  Future<String> branchHead(RepoRef ref, String branch) async {
    final data = _map(await _get('${ref.path}/git/ref/heads/${_enc(branch)}'));
    return '${_map(data['object'])['sha']}';
  }

  Future<RepoTree> tree(RepoRef ref, String branch) async {
    final sha = await branchHead(ref, branch);
    final data = _map(await _get('${ref.path}/git/trees/$sha', {'recursive': 1}));
    return RepoTree(
      commitSha: sha,
      entries: [for (final e in _list(data['tree'])) TreeEntry.fromJson(e)],
      truncated: data['truncated'] == true,
    );
  }

  /// Raw text of [path] at [ref] (branch, tag or sha).
  Future<String> file(RepoRef repo, String path, {String? ref}) async {
    final data = await _send(
      'GET',
      '${repo.path}/contents/${_encPath(path)}',
      query: {'ref': ref},
      accept: 'application/vnd.github.raw+json',
    );
    return data is String ? data : '';
  }

  /// Code search (default branch only — a GitHub limitation).
  Future<List<String>> searchCode(RepoRef repo, String query) async {
    final data = _map(await _get('search/code', {
      'q': '$query repo:${repo.fullName}',
      'per_page': 30,
    }));
    return [for (final i in _list(data['items'])) '${_map(i)['path']}'];
  }

  Future<List<Commit>> commits(RepoRef repo, {String? branch, DateTime? since, int perPage = 30}) async {
    final data = await _get('${repo.path}/commits', {
      'sha': branch,
      'since': since?.toUtc().toIso8601String(),
      'per_page': perPage,
    });
    return [for (final c in _list(data)) Commit.fromJson(c)];
  }

  Future<void> createBranch(RepoRef repo, {required String name, required String fromSha}) =>
      _send('POST', '${repo.path}/git/refs', body: {'ref': 'refs/heads/$name', 'sha': fromSha});

  /// Writes every change in [changes] as ONE commit (path → content, or null
  /// to delete). Creates [branch] from [baseBranch] first if needed.
  /// Returns the new commit sha.
  Future<String> commitChanges(
    RepoRef repo, {
    required String branch,
    required Map<String, String?> changes,
    required String message,
    String? baseBranch,
  }) async {
    if (changes.isEmpty) throw const ApiError('Nothing to commit.');

    String parentSha;
    var isNewBranch = false;
    try {
      parentSha = await branchHead(repo, branch);
    } on ApiError catch (e) {
      if (!e.isNotFound || baseBranch == null) rethrow;
      parentSha = await branchHead(repo, baseBranch);
      isNewBranch = true;
    }

    final parent = _map(await _get('${repo.path}/git/commits/$parentSha'));
    final baseTree = '${_map(parent['tree'])['sha']}';

    final tree = _map(await _send('POST', '${repo.path}/git/trees', body: {
      'base_tree': baseTree,
      'tree': [
        for (final e in changes.entries)
          {
            'path': e.key,
            'mode': '100644',
            'type': 'blob',
            if (e.value == null) 'sha': null else 'content': e.value,
          },
      ],
    }));

    final commit = _map(await _send('POST', '${repo.path}/git/commits', body: {
      'message': message,
      'tree': tree['sha'],
      'parents': [parentSha],
    }));
    final sha = '${commit['sha']}';

    if (isNewBranch) {
      await createBranch(repo, name: branch, fromSha: sha);
    } else {
      await _send('PATCH', '${repo.path}/git/refs/heads/${_enc(branch)}', body: {'sha': sha});
    }
    return sha;
  }

  // ── Pull requests ──────────────────────────────────────────────────────

  Future<List<PullRequest>> pulls(RepoRef repo, {String state = 'open'}) async {
    final data = await _get('${repo.path}/pulls', {'state': state, 'per_page': 50, 'sort': 'updated', 'direction': 'desc'});
    return [for (final p in _list(data)) PullRequest.fromJson(p, repo: repo)];
  }

  /// Cross-repo PR inbox via search, e.g. `review-requested:@me`.
  Future<List<PullRequest>> searchPulls(String qualifiers) async {
    final data = _map(await _get('search/issues', {
      'q': 'is:pr is:open archived:false $qualifiers',
      'sort': 'updated',
      'per_page': 50,
    }));
    return [for (final p in _list(data['items'])) PullRequest.fromJson(p)];
  }

  Future<PullRequest> pull(RepoRef repo, int number) async =>
      PullRequest.fromJson(await _get('${repo.path}/pulls/$number'), repo: repo);

  Future<List<PrFile>> pullFiles(RepoRef repo, int number) async {
    final data = await _get('${repo.path}/pulls/$number/files', {'per_page': 100});
    return [for (final f in _list(data)) PrFile.fromJson(f)];
  }

  Future<List<Comment>> pullReviews(RepoRef repo, int number) async {
    final data = await _get('${repo.path}/pulls/$number/reviews');
    return [
      for (final r in _list(data))
        if ('${_map(r)['body']}'.trim().isNotEmpty) Comment.fromJson(r),
    ];
  }

  Future<PullRequest> openPull(
    RepoRef repo, {
    required String title,
    required String head,
    required String base,
    String body = '',
    bool draft = false,
  }) async => PullRequest.fromJson(
    await _send('POST', '${repo.path}/pulls', body: {
      'title': title,
      'head': head,
      'base': base,
      'body': body,
      'draft': draft,
    }),
    repo: repo,
  );

  Future<void> review(
    RepoRef repo,
    int number, {
    required ReviewEvent event,
    String body = '',
    List<({String path, int line, String body})> comments = const [],
  }) => _send('POST', '${repo.path}/pulls/$number/reviews', body: {
    'event': switch (event) {
      ReviewEvent.approve => 'APPROVE',
      ReviewEvent.requestChanges => 'REQUEST_CHANGES',
      ReviewEvent.comment => 'COMMENT',
    },
    if (body.isNotEmpty) 'body': body,
    if (comments.isNotEmpty)
      'comments': [
        for (final c in comments) {'path': c.path, 'line': c.line, 'side': 'RIGHT', 'body': c.body},
      ],
  });

  Future<void> merge(RepoRef repo, int number, {MergeMethod method = MergeMethod.squash}) =>
      _send('PUT', '${repo.path}/pulls/$number/merge', body: {'merge_method': method.name});

  // ── Issues ─────────────────────────────────────────────────────────────

  Future<List<Issue>> issues(RepoRef repo, {String state = 'open'}) async {
    final data = await _get('${repo.path}/issues', {'state': state, 'per_page': 50, 'sort': 'updated'});
    return [
      for (final i in _list(data))
        if (_map(i)['pull_request'] == null) Issue.fromJson(i, repo: repo),
    ];
  }

  Future<Issue> issue(RepoRef repo, int number) async =>
      Issue.fromJson(await _get('${repo.path}/issues/$number'), repo: repo);

  Future<List<Comment>> issueComments(RepoRef repo, int number) async {
    final data = await _get('${repo.path}/issues/$number/comments', {'per_page': 100});
    return [for (final c in _list(data)) Comment.fromJson(c)];
  }

  Future<void> comment(RepoRef repo, int number, String body) =>
      _send('POST', '${repo.path}/issues/$number/comments', body: {'body': body});

  Future<Issue> createIssue(RepoRef repo, {required String title, String body = '', List<String> labels = const []}) async =>
      Issue.fromJson(
        await _send('POST', '${repo.path}/issues', body: {'title': title, 'body': body, if (labels.isNotEmpty) 'labels': labels}),
        repo: repo,
      );

  Future<void> setIssueState(RepoRef repo, int number, {required bool open}) =>
      _send('PATCH', '${repo.path}/issues/$number', body: {'state': open ? 'open' : 'closed'});

  // ── Actions ────────────────────────────────────────────────────────────

  Future<List<WorkflowRun>> runs(RepoRef repo, {String? branch, int perPage = 30}) async {
    final data = _map(await _get('${repo.path}/actions/runs', {'branch': branch, 'per_page': perPage}));
    return [for (final r in _list(data['workflow_runs'])) WorkflowRun.fromJson(r)];
  }

  Future<WorkflowRun> run(RepoRef repo, int id) async =>
      WorkflowRun.fromJson(await _get('${repo.path}/actions/runs/$id'));

  Future<List<Job>> jobs(RepoRef repo, int runId) async {
    final data = _map(await _get('${repo.path}/actions/runs/$runId/jobs', {'per_page': 50}));
    return [for (final j in _list(data['jobs'])) Job.fromJson(j)];
  }

  /// Plain-text log for one job (GitHub redirects to a signed URL).
  Future<String> jobLog(RepoRef repo, int jobId) async {
    final data = await _send('GET', '${repo.path}/actions/jobs/$jobId/logs', accept: 'text/plain');
    return data is String ? data : '';
  }

  Future<void> rerun(RepoRef repo, int runId, {bool failedOnly = true}) =>
      _send('POST', '${repo.path}/actions/runs/$runId/${failedOnly ? 'rerun-failed-jobs' : 'rerun'}');

  Future<void> cancelRun(RepoRef repo, int runId) =>
      _send('POST', '${repo.path}/actions/runs/$runId/cancel');

  Future<List<Workflow>> workflows(RepoRef repo) async {
    final data = _map(await _get('${repo.path}/actions/workflows', {'per_page': 100}));
    return [for (final w in _list(data['workflows'])) Workflow.fromJson(w)];
  }

  Future<void> dispatch(RepoRef repo, int workflowId, {required String ref}) =>
      _send('POST', '${repo.path}/actions/workflows/$workflowId/dispatches', body: {'ref': ref});

  // ── Insights ───────────────────────────────────────────────────────────

  Future<List<Release>> releases(RepoRef repo) async {
    final data = await _get('${repo.path}/releases', {'per_page': 10});
    return [for (final r in _list(data)) Release.fromJson(r)];
  }

  Future<List<Issue>> searchIssues(String query, {int perPage = 50}) async {
    final data = _map(await _get('search/issues', {'q': query, 'per_page': perPage, 'sort': 'updated'}));
    return [for (final i in _list(data['items'])) Issue.fromJson(i)];
  }

  static String _enc(String ref) => ref.split('/').map(Uri.encodeComponent).join('/');
  static String _encPath(String path) => path.split('/').map(Uri.encodeComponent).join('/');
}
