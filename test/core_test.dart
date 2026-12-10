import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:slash/core/net/api_error.dart';
import 'package:slash/core/net/sse.dart';
import 'package:slash/core/util/format.dart';
import 'package:slash/core/util/fuzzy.dart';
import 'package:slash/core/util/line_diff.dart';

Stream<List<int>> chunks(List<String> parts) =>
    Stream.fromIterable(parts.map(utf8.encode));

void main() {
  group('decodeSse', () {
    test('joins events split across chunk boundaries', () async {
      final events = await decodeSse(chunks([
        'event: ping\nda',
        'ta: {"a":1}\n\n',
        ': comment\r\ndata: line1\r\ndata: line2\r\n\r\n',
        'data: tail',
      ])).toList();

      expect(events, hasLength(3));
      expect(events[0].event, 'ping');
      expect(events[0].data, '{"a":1}');
      expect(events[1].event, isNull);
      expect(events[1].data, 'line1\nline2');
      expect(events[2].data, 'tail');
    });
  });

  group('LineDiff', () {
    test('identical text has no changes', () {
      final d = LineDiff.compute('a\nb\nc', 'a\nb\nc');
      expect(d.isEmpty, isTrue);
      expect(d.hunks(), isEmpty);
    });

    test('counts insertions and deletions', () {
      final d = LineDiff.compute('a\nb\nc\nd', 'a\nB\nc\nd\ne');
      expect(d.additions, 2);
      expect(d.deletions, 1);
      final kept = d.lines.where((l) => l.op == DiffOp.equal).map((l) => l.text);
      expect(kept, ['a', 'c', 'd']);
    });

    test('new file and deleted file', () {
      expect(LineDiff.compute('', 'x\ny').additions, 2);
      expect(LineDiff.compute('x\ny', '').deletions, 2);
    });

    test('produces a unified diff with correct hunk headers', () {
      final before = List.generate(20, (i) => 'line $i').join('\n');
      final after = before.replaceFirst('line 10', 'line ten');
      final unified = LineDiff.compute(before, after).unified(path: 'f.txt');
      expect(unified, contains('@@ -8,7 +8,7 @@'));
      expect(unified, contains('-line 10'));
      expect(unified, contains('+line ten'));
    });

    test('line numbers line up on both sides', () {
      final d = LineDiff.compute('a\nb\nc', 'z\na\nc');
      final inserted = d.lines.firstWhere((l) => l.op == DiffOp.insert);
      final deleted = d.lines.firstWhere((l) => l.op == DiffOp.delete);
      expect(inserted.newNumber, 1);
      expect(deleted.oldNumber, 2);
    });
  });

  group('fuzzy', () {
    test('matches subsequences and rejects others', () {
      expect(fuzzyMatch('rv', '/review'), isNotNull);
      expect(fuzzyMatch('xyz', '/review'), isNull);
    });

    test('ranks word-boundary and prefix hits first', () {
      final ranked = fuzzyRank('pr', ['/deploy prod', '/pr list', 'open repo'], (s) => s);
      expect(ranked.first, '/pr list');
    });

    test('empty query keeps order', () {
      expect(fuzzyRank('', ['b', 'a'], (s) => s), ['b', 'a']);
    });
  });

  group('format', () {
    test('timeAgo', () {
      final now = DateTime(2026, 1, 10, 12);
      expect(timeAgo(now.subtract(const Duration(seconds: 10)), now: now), 'just now');
      expect(timeAgo(now.subtract(const Duration(minutes: 5)), now: now), '5m');
      expect(timeAgo(now.subtract(const Duration(hours: 3)), now: now), '3h');
      expect(timeAgo(now.subtract(const Duration(days: 2)), now: now), '2d');
    });

    test('languageForPath', () {
      expect(languageForPath('lib/main.dart'), 'dart');
      expect(languageForPath('Dockerfile'), 'dockerfile');
      expect(languageForPath('a/b.tsx'), 'typescript');
      expect(languageForPath('README'), 'plaintext');
    });

    test('formatBytes', () {
      expect(formatBytes(512), '512 B');
      expect(formatBytes(1536), '1.5 KB');
    });
  });

  group('ApiError', () {
    test('extracts nested and flat messages', () {
      expect(
        ApiError.fromResponse(400, '{"error":{"message":"bad model"}}').message,
        'bad model',
      );
      expect(ApiError.fromResponse(404, '{"message":"Not Found"}').message, 'Not Found');
      expect(ApiError.fromResponse(500, '').message, contains('trouble'));
      expect(ApiError.fromResponse(401, '{}').isAuth, isTrue);
    });
  });
}
