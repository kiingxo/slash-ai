import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:slash/design/design.dart';
import 'package:slash/features/pulls/pull_widgets.dart';
import 'package:slash/features/pulls/ai_review.dart';
import 'package:slash/github/models.dart';

const _patch = '''@@ -1,4 +1,5 @@
 line one
-old two
+new two
+added three
 line four
\\ No newline at end of file
@@ -20,3 +21,2 @@ void main() {
 context 21
-removed
 context 22''';

PullRequest _pr({String body = 'Adds things.'}) => PullRequest(
  repo: const RepoRef('acme', 'app'),
  number: 7,
  title: 'Add things',
  author: const GhUser(login: 'dev'),
  state: PrState.open,
  body: body,
  headRef: 'feat',
  baseRef: 'main',
);

void main() {
  group('extractJsonObject', () {
    test('strips fences and surrounding prose', () {
      const raw = 'Sure! Here it is:\n```json\n{"a": 1}\n```\nHope that helps.';
      expect(extractJsonObject(raw), '{"a": 1}');
    });

    test('handles braces inside strings and nested objects', () {
      const raw = 'x {"s": "a } b {", "o": {"k": [1, {"z": 2}]}} trailing }';
      expect(extractJsonObject(raw), '{"s": "a } b {", "o": {"k": [1, {"z": 2}]}}');
    });

    test('returns null without an object', () {
      expect(extractJsonObject('no json here'), isNull);
      expect(extractJsonObject('{"unterminated": 1'), isNull);
    });
  });

  group('parseAiReview', () {
    test('parses a well-formed reply', () {
      final r = parseAiReview('''```json
{"summary": "Looks fine.", "risk": "high", "comments": [
  {"path": "a.dart", "line": 3, "body": "Null check", "severity": "issue"},
  {"path": "b.dart", "line": "12", "body": "Rename", "severity": "nit"}
]}
```''');
      expect(r.summary, 'Looks fine.');
      expect(r.risk, ReviewRisk.high);
      expect(r.comments, hasLength(2));
      expect(r.comments[0].severity, CommentSeverity.issue);
      expect(r.comments[1].line, 12);
      expect(r.comments[1].severity, CommentSeverity.nit);
    });

    test('tolerates missing and unknown fields', () {
      final r = parseAiReview('{"risk": "spicy", "comments": [{"path": "", "body": "x"}, {"path": "a", "body": "y", "severity": "??"}]}');
      expect(r.risk, ReviewRisk.medium);
      expect(r.summary, isNotEmpty);
      expect(r.comments, hasLength(1));
      expect(r.comments.single.line, 0);
      expect(r.comments.single.severity, CommentSeverity.suggestion);
    });

    test('throws on non-JSON', () {
      expect(() => parseAiReview('I could not review this.'), throwsFormatException);
    });
  });

  group('patch lines', () {
    test('commentableLines covers added and context lines on the new side', () {
      expect(commentableLines(_patch), {1, 2, 3, 4, 21, 22});
    });

    test('hunk header without counts', () {
      expect(commentableLines('@@ -3 +3 @@\n-a\n+b'), {3});
    });

    test('numberPatch prefixes new-file line numbers', () {
      final lines = numberPatch(_patch).split('\n');
      expect(lines[1].trim(), '1  line one');
      expect(lines[2].trim(), '-old two');
      expect(lines[3].trim(), '2 +new two');
    });

    test('validateComments flags lines outside the diff and unknown files', () {
      final files = [
        const PrFile(path: 'a.dart', status: 'modified', patch: _patch),
        const PrFile(path: 'img.png', status: 'added'),
      ];
      final out = validateComments([
        const AiReviewComment(path: 'a.dart', line: 3, body: 'ok'),
        const AiReviewComment(path: 'a.dart', line: 10, body: 'gap'),
        const AiReviewComment(path: 'nope.dart', line: 1, body: 'missing'),
        const AiReviewComment(path: 'img.png', line: 1, body: 'binary'),
        const AiReviewComment(path: 'a.dart', line: 0, body: 'no line'),
      ], files);
      expect(out.map((c) => c.isValid), [true, false, false, false, false]);
      expect(out[1].problem, contains('not part of the diff'));
    });
  });

  group('buildReviewPrompt', () {
    test('includes metadata and numbered patches', () {
      final p = buildReviewPrompt(_pr(), [const PrFile(path: 'a.dart', status: 'modified', patch: _patch)]);
      expect(p.prompt, contains('acme/app'));
      expect(p.prompt, contains('### a.dart'));
      expect(p.isPartial, isFalse);
      expect(p.includedFiles, 1);
    });

    test('truncates and omits politely when over budget', () {
      final big = '@@ -1,1 +1,400 @@\n${List.generate(400, (i) => '+line $i').join('\n')}';
      final p = buildReviewPrompt(
        _pr(),
        [
          PrFile(path: 'big.dart', status: 'added', patch: big),
          PrFile(path: 'later.dart', status: 'added', patch: big),
          const PrFile(path: 'bin.png', status: 'added'),
        ],
        budget: 2000,
        perFileBudget: 2000,
      );
      expect(p.truncatedFiles, ['big.dart']);
      expect(p.omittedFiles, containsAll(['later.dart', 'bin.png']));
      expect(p.isPartial, isTrue);
      expect(p.prompt, contains('patch truncated'));
    });
  });

  test('composeReviewBody folds unanchored comments into the body', () {
    final body = composeReviewBody('Summary', ReviewRisk.low, [
      const AiReviewComment(path: 'x.dart', line: 9, body: 'Check this'),
    ]);
    expect(body, startsWith('Summary'));
    expect(body, contains('**Risk:** low'));
    expect(body, contains('`x.dart:9` — Check this'));
  });

  testWidgets('PullRow renders at phone width without overflow', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pr = PullRequest(
      repo: const RepoRef('some-organisation', 'a-repository-with-a-long-name'),
      number: 12345,
      title: 'Refactor the networking layer so retries and timeouts are configurable per request',
      author: const GhUser(login: 'contributor-with-long-name'),
      state: PrState.draft,
      updatedAt: DateTime.now().subtract(const Duration(hours: 3)),
      additions: 1200,
      deletions: 340,
      comments: 8,
      labels: const ['enhancement', 'networking', 'breaking-change', 'v2'],
    );
    await tester.pumpWidget(MaterialApp(
      theme: SlashTheme.dark(),
      home: Scaffold(body: PullRow(pr: pr, onTap: () {})),
    ));
    expect(tester.takeException(), isNull);
    expect(find.text('DRAFT'), findsOneWidget);
    expect(find.text('+1'), findsOneWidget);
  });
}
