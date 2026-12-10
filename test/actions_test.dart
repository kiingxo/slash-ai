import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:slash/design/design.dart';
import 'package:slash/features/actions/ci_logic.dart';
import 'package:slash/features/actions/run_widgets.dart';
import 'package:slash/github/models.dart';

WorkflowRun _run(int id, RunStatus status, {String name = 'CI', String branch = 'main'}) => WorkflowRun(
  id: id,
  name: name,
  status: status,
  branch: branch,
  event: 'push',
  runNumber: id,
);

void main() {
  group('log cleaning', () {
    test('strips ANSI codes, BOM, timestamps and renders workflow commands', () {
      const raw =
          '﻿2024-05-01T10:00:00.1234567Z ##[group]Run flutter test\r\n'
          '2024-05-01T10:00:01.0000000Z \x1B[31mFAILED\x1B[0m: widget test\n'
          '2024-05-01T10:00:02.0000000Z ##[endgroup]\n'
          '2024-05-01T10:00:03.0000000Z ##[error]Process completed with exit code 1.\n';
      final lines = cleanLog(raw);
      expect(lines, [
        '▸ Run flutter test',
        'FAILED: widget test',
        'Error: Process completed with exit code 1.',
      ]);
    });

    test('keeps timestamps when asked', () {
      final lines = cleanLog('2024-05-01T10:00:00.1Z hello\n', stripTimestamps: false);
      expect(lines, ['2024-05-01T10:00:00.1Z hello']);
    });

    test('stripAnsi handles OSC and cursor sequences', () {
      expect(stripAnsi('\x1B]0;title\x07ok\x1B[2K\x1B[1;32mgreen\x1B[0m'), 'okgreen');
    });

    test('empty log yields no lines', () {
      expect(cleanLog(''), isEmpty);
      expect(cleanLog('\n'), isEmpty);
    });
  });

  group('error finding', () {
    final lines = ['setup', 'compiling', 'TypeError: x is undefined', 'tests FAILED', 'Exception thrown', 'done'];

    test('matches error / failed / exception case-insensitively', () {
      expect(errorLines(lines), [2, 3, 4]);
      expect(firstErrorLine(lines), 2);
      expect(firstErrorLine(['all good']), isNull);
    });

    test('search is case-insensitive and ignores blank queries', () {
      expect(searchLines(lines, 'FAIL'), [3]);
      expect(searchLines(lines, '  '), isEmpty);
    });
  });

  group('excerpts', () {
    test('returns the whole log when it fits', () {
      final ex = excerptLog(['a', 'b', 'c'], budget: 100);
      expect(ex.text, 'a\nb\nc');
      expect(ex.truncated, isFalse);
    });

    test('keeps the tail and error windows within budget, marking gaps', () {
      final lines = [
        for (var i = 0; i < 1000; i++) i == 100 ? 'error: boom happened here' : 'line $i padding padding padding',
      ];
      final ex = excerptLog(lines, budget: 4000, context: 2, tail: 20);
      expect(ex.truncated, isTrue);
      expect(ex.text.length, lessThanOrEqualTo(4000 + 200));
      expect(ex.text, contains('error: boom happened here'));
      expect(ex.text, contains('line 98 '));
      expect(ex.text, contains('line 999 '));
      expect(ex.text, contains('lines omitted'));
      expect(ex.text, isNot(contains('line 500 ')));
    });

    test('diagnosis context splits the budget between jobs', () {
      final big = [for (var i = 0; i < 5000; i++) 'noise line $i'];
      final ctx = buildDiagnosisContext({'build': big, 'test': ['failed: x']}, maxChars: 10000);
      expect(ctx.text.length, lessThan(11000));
      expect(ctx.truncated, isTrue);
      expect(ctx.text, contains('===== JOB: build'));
      expect(ctx.text, contains('failed: x'));
    });
  });

  group('health', () {
    test('success rate ignores cancelled/active runs; latest per workflow', () {
      final runs = [
        _run(6, RunStatus.running, name: 'Deploy'),
        _run(5, RunStatus.failure),
        _run(4, RunStatus.success, name: 'Deploy'),
        _run(3, RunStatus.success),
        _run(2, RunStatus.cancelled),
        _run(1, RunStatus.success, name: 'Lint'),
      ];
      final h = RunHealth.from(runs);
      expect(h.successRate, closeTo(0.75, 1e-9));
      expect(h.latestByWorkflow.map((r) => r.id), [6, 5, 1]);
      expect(RunHealth.from(const []).successRate, isNull);
    });

    test('filters', () {
      final runs = [
        _run(1, RunStatus.failure, branch: 'feat'),
        _run(2, RunStatus.success, branch: 'main'),
      ];
      expect(filterRuns(runs, RunFilter.all), hasLength(2));
      expect(filterRuns(runs, RunFilter.failing).single.id, 1);
      expect(filterRuns(runs, RunFilter.branch, branch: 'main').single.id, 2);
    });
  });

  group('widgets', () {
    setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

    for (final width in [360.0, 1000.0]) {
      testWidgets('runs list renders without overflow at ${width.toInt()}px', (tester) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final runs = [
          WorkflowRun(
            id: 1,
            name: 'A very long workflow name that keeps going and going',
            status: RunStatus.running,
            branch: 'feature/some-really-long-branch-name-for-testing',
            event: 'pull_request',
            title: 'Fix: an extremely long commit title that should be ellipsised nicely on phones',
            runNumber: 1234,
            actor: const GhUser(login: 'someone-with-a-long-login'),
            createdAt: DateTime.now().subtract(const Duration(minutes: 3)),
            updatedAt: DateTime.now(),
          ),
          for (var i = 2; i < 30; i++) _run(i, i.isEven ? RunStatus.success : RunStatus.failure, name: 'wf$i'),
        ];
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(extensions: const [SlashPalette.dark]),
          home: Scaffold(
            body: ListView(
              children: [
                HealthStrip(health: RunHealth.from(runs), onOpen: (_) {}),
                for (final r in runs.take(3)) RunTile(run: r, onTap: () {}),
              ],
            ),
          ),
        ));
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(find.byType(RunTile), findsNWidgets(3));
      });
    }
  });
}
