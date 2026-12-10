import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:slash/design/design.dart';
import 'package:slash/features/insights/insights_widgets.dart';
import 'package:slash/features/insights/pulse.dart';
import 'package:slash/features/insights/pulse_pdf.dart';
import 'package:slash/github/github_client.dart';
import 'package:slash/github/models.dart';

const repo = RepoRef('acme', 'app');

Map<String, Object?> _commit(String sha, String login, DateTime at) => {
  'sha': sha,
  'author': {'login': login, 'avatar_url': 'https://a/$login'},
  'commit': {
    'message': 'feat: $sha\n\nbody',
    'author': {'name': login, 'date': at.toUtc().toIso8601String()},
  },
};

Map<String, Object?> _issue(int n, {bool pr = false, String state = 'open'}) => {
  'number': n,
  'title': 'Item $n',
  'state': state,
  'user': {'login': 'dev'},
  'repository_url': 'https://api.github.com/repos/acme/app',
  'updated_at': DateTime.now().toUtc().toIso8601String(),
  if (pr) 'pull_request': {'url': 'x'},
};

Map<String, Object?> _run(int id, String conclusion, DateTime at, {String name = 'CI'}) => {
  'id': id,
  'name': name,
  'status': 'completed',
  'conclusion': conclusion,
  'head_branch': 'main',
  'event': 'push',
  'run_number': id,
  'created_at': at.toUtc().toIso8601String(),
  'updated_at': at.toUtc().toIso8601String(),
};

void main() {
  final now = DateTime(2026, 12, 10, 15, 30);

  test('search date is UTC ISO with seconds', () {
    expect(searchDate(DateTime.utc(2026, 1, 2, 3, 4, 5)), '2026-01-02T03:04:05Z');
  });

  test('gatherPulse queries every source and isolates failures', () async {
    final queries = <String>[];
    final gh = GitHubClient('t', httpClient: MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/commits')) {
        expect(req.url.queryParameters['since'], isNotNull);
        return http.Response(jsonEncode([
          _commit('a1', 'ann', now.subtract(const Duration(hours: 2))),
          _commit('b2', 'bob', now.subtract(const Duration(days: 1, hours: 1))),
          _commit('c3', 'ann', now.subtract(const Duration(days: 2))),
        ]), 200);
      }
      if (path == '/search/issues') {
        final q = req.url.queryParameters['q']!;
        queries.add(q);
        if (q.contains('is:issue is:closed')) return http.Response('{"message":"boom"}', 500);
        final items = q.contains('is:pr')
            ? [_issue(1, pr: true), _issue(2, pr: true, state: 'closed')]
            : [_issue(3)];
        return http.Response(jsonEncode({'items': items}), 200);
      }
      if (path.endsWith('/actions/runs')) {
        return http.Response(jsonEncode({
          'workflow_runs': [
            _run(10, 'success', now.subtract(const Duration(hours: 1))),
            _run(9, 'failure', now.subtract(const Duration(hours: 3)), name: 'Deploy'),
            _run(8, 'success', now.subtract(const Duration(days: 3))),
            _run(7, 'failure', now.subtract(const Duration(days: 20))),
          ],
        }), 200);
      }
      if (path.endsWith('/releases')) {
        return http.Response(jsonEncode([
          {'tag_name': 'v1.2.0', 'name': 'v1.2', 'published_at': now.subtract(const Duration(days: 1)).toUtc().toIso8601String()},
          {'tag_name': 'v1.0.0', 'name': 'v1', 'published_at': now.subtract(const Duration(days: 90)).toUtc().toIso8601String()},
        ]), 200);
      }
      return http.Response('not found', 404);
    }));

    final d = await gatherPulse(gh, repo, PulseWindow.week, now: now);
    expect(d.commits, hasLength(3));
    expect(d.prsOpened, hasLength(2));
    expect(d.issuesOpened, hasLength(1));
    expect(d.issuesClosed, isEmpty);
    expect(d.errors.keys, ['closed issues']);
    expect(d.runs.map((r) => r.id), [10, 9, 8]);
    expect(d.releases.single.tag, 'v1.2.0');
    expect(queries, everyElement(startsWith('repo:acme/app ')));
    expect(queries.any((q) => q.contains('is:merged merged:>=')), isTrue);

    final s = PulseStats.from(d);
    expect(s.commitBuckets, hasLength(7));
    expect(s.commitBuckets.reduce((a, b) => a + b), 3);
    expect(s.commitBuckets.last, 1); // today
    expect(s.contributors.first.name, 'ann');
    expect(s.contributors.first.commits, 2);
    expect(s.ciSuccessRate, closeTo(2 / 3, 1e-9));
    expect(s.failingWorkflows, {'Deploy': 1});
    expect(s.timeline.map((e) => e.kind), containsAll([PulseEventKind.release, PulseEventKind.merged, PulseEventKind.ciFailure]));

    final prompt = pulseDigestPrompt(d, s);
    expect(prompt, contains('Commits: 3'));
    expect(prompt, contains('Unavailable data: closed issues'));
    expect(prompt, contains('ann (2)'));

    final pdf = await buildPulsePdf(d, s, digest: '## Highlights\n- Shipped **v1.2** — nice → 🎉');
    expect(utf8.decode(pdf.sublist(0, 5), allowMalformed: true), '%PDF-');
  });

  test('24h window buckets by hour', () {
    final d = PulseData(
      repo: repo,
      window: PulseWindow.day,
      since: now.subtract(const Duration(hours: 24)),
      generatedAt: now,
      commits: [
        Commit(sha: '1', message: 'x', authorName: 'Ann', date: now.subtract(const Duration(minutes: 10))),
        Commit(sha: '2', message: 'y', authorName: 'Ann', date: now.subtract(const Duration(hours: 5))),
        Commit(sha: '3', message: 'z', authorName: 'Bo', date: now.subtract(const Duration(days: 3))),
      ],
    );
    final s = PulseStats.from(d);
    expect(s.commitBuckets, hasLength(24));
    expect(s.commitBuckets.last, 1);
    expect(s.commitBuckets[23 - 5], 1);
    expect(s.commitBuckets.reduce((a, b) => a + b), 2);
    expect(s.ciSuccessRate, isNull);
    expect(s.bucketStarts.last, DateTime(2026, 12, 10, 15));
  });

  test('pdfSafe maps typography and drops unsupported glyphs', () {
    expect(pdfSafe('a — b → c “d” 🎉é'), 'a - b -> c "d" é');
  });

  for (final width in [360.0, 1000.0]) {
    testWidgets('pulse widgets render without overflow at ${width.toInt()}px', (tester) async {
      GoogleFonts.config.allowRuntimeFetching = false;
      tester.view.physicalSize = Size(width, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final d = PulseData(
        repo: repo,
        window: PulseWindow.month,
        since: now.subtract(const Duration(days: 30)),
        generatedAt: now,
        commits: [
          for (var i = 0; i < 40; i++)
            Commit(sha: '$i', message: 'm', authorName: 'author-with-a-long-name-$i', date: now.subtract(Duration(hours: i * 13))),
        ],
        releases: [Release(tag: 'v2', name: 'A release with a really long descriptive name', publishedAt: now)],
      );
      final s = PulseStats.from(d);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(extensions: const [SlashPalette.dark]),
        home: Scaffold(
          body: ListView(
            children: [
              TileGrid(children: [
                for (var i = 0; i < 5; i++)
                  KpiTile(label: 'Issues opened / closed', value: '100+', icon: Icons.adjust_rounded, detail: '12 opened · 3 still open'),
              ]),
              CommitsChart(buckets: s.commitBuckets, starts: s.bucketStarts, hourly: false),
              ContributorsPanel(contributors: s.contributors),
              TimelinePanel(events: s.timeline),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(KpiTile), findsNWidgets(5));
    });
  }
}
