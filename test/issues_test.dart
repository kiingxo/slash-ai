import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:slash/design/design.dart';
import 'package:slash/features/issues/issue_widgets.dart';
import 'package:slash/features/issues/issues_state.dart';
import 'package:slash/features/pulls/pull_widgets.dart';
import 'package:slash/github/models.dart';

Issue _issue({String title = 'Crash on login', List<String> labels = const ['bug']}) => Issue(
  repo: const RepoRef('acme', 'app'),
  number: 42,
  title: title,
  author: const GhUser(login: 'octo'),
  open: true,
  labels: labels,
);

void main() {
  _rowSmokeTests();

  group('parseIssueDraft', () {
    test('parses fenced JSON and trims a trailing period', () {
      final d = parseIssueDraft('```json\n{"title": "Fix login crash on Android.", "body": "## Summary\\nIt crashes."}\n```');
      expect(d.title, 'Fix login crash on Android');
      expect(d.body, '## Summary\nIt crashes.');
    });

    test('rejects drafts without a title', () {
      expect(() => parseIssueDraft('{"body": "x"}'), throwsFormatException);
      expect(() => parseIssueDraft('nothing'), throwsFormatException);
    });
  });

  test('buildIssueDraftPrompt includes notes and repo', () {
    final p = buildIssueDraftPrompt('  button broken  ', const RepoRef('acme', 'app'));
    expect(p, contains('acme/app'));
    expect(p, contains('button broken'));
    expect(p, contains('"title"'));
  });

  group('issueMatches', () {
    test('matches all words across title, number, author and labels', () {
      final i = _issue();
      expect(issueMatches(i, ''), isTrue);
      expect(issueMatches(i, 'crash octo'), isTrue);
      expect(issueMatches(i, '#42'), isTrue);
      expect(issueMatches(i, 'BUG login'), isTrue);
      expect(issueMatches(i, 'crash feature'), isFalse);
    });

    test('filters by label', () {
      expect(issueMatches(_issue(), '', label: 'bug'), isTrue);
      expect(issueMatches(_issue(), '', label: 'docs'), isFalse);
    });
  });
}

// Rendering smoke tests at phone width — catches overflows in list rows.
Widget _host(Widget child) => MaterialApp(
  theme: SlashTheme.dark(),
  home: MediaQuery(
    data: const MediaQueryData(size: Size(360, 800)),
    child: Scaffold(body: SizedBox(width: 360, child: SingleChildScrollView(child: child))),
  ),
);

void _rowSmokeTests() {
  testWidgets('IssueRow and ConversationTile render at phone width', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final issue = _issue(
      title: 'A very long issue title that keeps going and going to make sure it wraps nicely on small phones',
      labels: const ['bug', 'needs-triage', 'android', 'priority: high', 'extra'],
    );
    await tester.pumpWidget(_host(Column(children: [
      IssueRow(issue: issue, onTap: () {}),
      ConversationTile(comment: Comment(author: const GhUser(login: 'someone-with-a-long-handle'), body: '**Hi** there', createdAt: DateTime(2026))),
    ])));
    expect(tester.takeException(), isNull);
    expect(find.textContaining('#42'), findsOneWidget);
    expect(find.text('+1'), findsOneWidget);
  });
}
