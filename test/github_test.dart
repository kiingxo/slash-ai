// ignore_for_file: avoid_dynamic_calls

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:slash/ai/agent/changeset.dart';
import 'package:slash/ai/agent/tools/repo_tools.dart';
import 'package:slash/github/github_client.dart';
import 'package:slash/github/models.dart';

/// A tiny fake of the GitHub REST endpoints Slash uses for code.
class FakeGitHub {
  final files = <String, String>{
    'README.md': '# Demo\n',
    'lib/main.dart': "void main() {\n  print('hello');\n}\n",
    'lib/src/util.dart': 'int add(int a, int b) => a + b;\n',
  };
  final requests = <http.Request>[];
  Map<String, Object?>? lastTree;
  Map<String, Object?>? lastCommit;
  String? updatedRef;
  String? createdRef;

  late final client = GitHubClient('t', httpClient: MockClient((req) async {
    requests.add(req);
    final path = req.url.path;
    Map<String, Object?>? body() =>
        req.body.isEmpty ? null : (jsonDecode(req.body) as Map).cast<String, Object?>();

    if (path.endsWith('/git/ref/heads/main')) {
      return http.Response(jsonEncode({'object': {'sha': 'c0ffee'}}), 200);
    }
    if (path.contains('/git/ref/heads/')) {
      return http.Response('{"message":"Not Found"}', 404);
    }
    if (path.contains('/git/trees/c0ffee')) {
      return http.Response(jsonEncode({
        'tree': [
          {'path': 'lib', 'type': 'tree', 'sha': 'd1'},
          for (final f in files.entries)
            {'path': f.key, 'type': 'blob', 'sha': 's_${f.key}', 'size': f.value.length},
        ],
      }), 200);
    }
    if (path.contains('/contents/')) {
      final file = Uri.decodeComponent(path.split('/contents/').last);
      final content = files[file];
      return content == null ? http.Response('{"message":"Not Found"}', 404) : http.Response(content, 200);
    }
    if (path.endsWith('/git/commits/c0ffee')) {
      return http.Response(jsonEncode({'tree': {'sha': 'tree0'}}), 200);
    }
    if (path.endsWith('/git/trees') && req.method == 'POST') {
      lastTree = body();
      return http.Response(jsonEncode({'sha': 'tree1'}), 201);
    }
    if (path.endsWith('/git/commits') && req.method == 'POST') {
      lastCommit = body();
      return http.Response(jsonEncode({'sha': 'commit1'}), 201);
    }
    if (path.contains('/git/refs/heads/') && req.method == 'PATCH') {
      updatedRef = path;
      return http.Response('{}', 200);
    }
    if (path.endsWith('/git/refs') && req.method == 'POST') {
      createdRef = '${body()!['ref']}@${body()!['sha']}';
      return http.Response('{}', 201);
    }
    return http.Response('{"message":"unhandled $path"}', 500);
  }));
}

void main() {
  const repo = RepoRef('acme', 'app');

  group('GitHubClient.commitChanges', () {
    test('creates one commit for many files on a new branch', () async {
      final gh = FakeGitHub();
      final sha = await gh.client.commitChanges(
        repo,
        branch: 'slash/feature',
        baseBranch: 'main',
        message: 'Add feature',
        changes: {'a.txt': 'A', 'README.md': null},
      );
      expect(sha, 'commit1');
      expect(gh.lastTree!['base_tree'], 'tree0');
      final entries = (gh.lastTree!['tree'] as List).cast<Map<String, Object?>>();
      expect(entries.first, containsPair('content', 'A'));
      expect(entries.last.containsKey('sha'), isTrue);
      expect(entries.last['sha'], isNull);
      expect(gh.lastCommit!['parents'], ['c0ffee']);
      expect(gh.createdRef, 'refs/heads/slash/feature@commit1');
      expect(gh.updatedRef, isNull);
    });

    test('fast-forwards an existing branch', () async {
      final gh = FakeGitHub();
      await gh.client.commitChanges(repo, branch: 'main', message: 'm', changes: {'x': 'y'});
      expect(gh.updatedRef, endsWith('/git/refs/heads/main'));
    });
  });

  group('models', () {
    test('PullRequest from search result recovers repo', () {
      final pr = PullRequest.fromJson({
        'number': 7,
        'title': 'Fix',
        'state': 'open',
        'draft': true,
        'user': {'login': 'me'},
        'repository_url': 'https://api.github.com/repos/acme/app',
      });
      expect(pr.repo, repo);
      expect(pr.state, PrState.draft);
    });

    test('WorkflowRun status mapping', () {
      WorkflowRun r(String s, String? c) => WorkflowRun.fromJson({'status': s, 'conclusion': c});
      expect(r('completed', 'success').status, RunStatus.success);
      expect(r('completed', 'timed_out').status, RunStatus.failure);
      expect(r('in_progress', null).status, RunStatus.running);
      expect(r('queued', null).status, RunStatus.queued);
    });

    test('RepoTree.children sorts dirs first', () {
      const tree = RepoTree(commitSha: 'x', entries: [
        TreeEntry(path: 'b.txt', type: 'blob', sha: '1'),
        TreeEntry(path: 'lib', type: 'tree', sha: '2'),
        TreeEntry(path: 'lib/x.dart', type: 'blob', sha: '3'),
        TreeEntry(path: 'A.md', type: 'blob', sha: '4'),
      ]);
      expect(tree.children('').map((e) => e.path), ['lib', 'A.md', 'b.txt']);
      expect(tree.children('lib').map((e) => e.path), ['lib/x.dart']);
    });
  });

  group('repo tools', () {
    late FakeGitHub gh;
    late RepoContext ctx;
    late Map<String, dynamic> tools;

    setUp(() {
      gh = FakeGitHub();
      ctx = RepoContext(github: gh.client, repo: repo, branch: 'main', changeset: Changeset());
      tools = {for (final t in repoTools(ctx)) t.name: t};
    });

    test('list_files with glob', () async {
      final out = await tools['list_files'].run({'glob': 'lib/**/*.dart'});
      expect(out.content, contains('lib/main.dart'));
      expect(out.content, contains('lib/src/util.dart'));
      expect(out.content, isNot(contains('README')));
    });

    test('read_file numbers lines', () async {
      final out = await tools['read_file'].run({'path': 'lib/main.dart'});
      expect(out.content, contains("    2    print('hello');"));
    });

    test('edit_file stages a change visible to later reads and diffs', () async {
      final edit = await tools['edit_file'].run({
        'path': 'lib/main.dart',
        'old_text': "print('hello')",
        'new_text': "print('hi')",
      });
      expect(edit.isError, isFalse);
      final read = await tools['read_file'].run({'path': 'lib/main.dart'});
      expect(read.content, contains("print('hi')"));
      expect(ctx.changeset.changes.single.diff.additions, 1);
      final diff = await tools['view_changes'].run(<String, Object?>{});
      expect(diff.content, contains("+  print('hi');"));
    });

    test('edit_file rejects ambiguous or missing text', () async {
      await tools['write_file'].run({'path': 'dup.txt', 'content': 'x\nx\n'});
      final ambiguous = await tools['edit_file'].run({'path': 'dup.txt', 'old_text': 'x', 'new_text': 'y'});
      expect(ambiguous.isError, isTrue);
      final missing = await tools['edit_file'].run({'path': 'dup.txt', 'old_text': 'zzz', 'new_text': 'y'});
      expect(missing.isError, isTrue);
    });

    test('search_code finds matches across files', () async {
      final out = await tools['search_code'].run({'pattern': r'add\('});
      expect(out.content, contains('lib/src/util.dart:1'));
    });

    test('new and deleted files show up in listings and commit payload', () async {
      await tools['write_file'].run({'path': 'docs/new.md', 'content': 'hi'});
      await tools['delete_file'].run({'path': 'README.md'});
      final list = await tools['list_files'].run(<String, Object?>{});
      expect(list.content, contains('docs/new.md'));
      expect(list.content, isNot(contains('README.md')));
      expect(ctx.changeset.toCommit(), {'README.md': null, 'docs/new.md': 'hi'});
    });

    test('reverting to original content drops the change', () async {
      await tools['write_file'].run({'path': 'README.md', 'content': '# Changed\n'});
      await tools['write_file'].run({'path': 'README.md', 'content': '# Demo\n'});
      expect(ctx.changeset.isEmpty, isTrue);
    });
  });

  test('globToRegex', () {
    expect(globToRegex('*.md').hasMatch('README.md'), isTrue);
    expect(globToRegex('*.md').hasMatch('docs/a.md'), isFalse);
    expect(globToRegex('lib/**/*.dart').hasMatch('lib/a/b/c.dart'), isTrue);
    expect(globToRegex('lib/**').hasMatch('lib/x.dart'), isTrue);
  });
}
