import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ai/agent/changeset.dart';
import 'package:slash/features/code/code_logic.dart';
import 'package:slash/features/code/code_session.dart';

void main() {
  group('extractFencedCode', () {
    test('pulls code out of a tagged block', () {
      const reply = 'Here you go:\n```dart\nvoid main() {}\n```\nDone.';
      expect(extractFencedCode(reply), 'void main() {}');
    });

    test('handles untagged blocks and CRLF', () {
      expect(extractFencedCode('```\r\na\r\nb\r\n```'), 'a\nb');
    });

    test('picks the longest of several blocks', () {
      const reply = '```\nx\n```\ntext\n```js\nconst a = 1;\nconst b = 2;\n```';
      expect(extractFencedCode(reply), 'const a = 1;\nconst b = 2;');
    });

    test('longer fences can contain shorter ones', () {
      const reply = '````md\n# Title\n```dart\nfoo();\n```\n````';
      expect(extractFencedCode(reply), '# Title\n```dart\nfoo();\n```');
    });

    test('tilde fences', () {
      expect(extractFencedCode('~~~python\nprint(1)\n~~~'), 'print(1)');
    });

    test('unterminated block runs to the end', () {
      expect(extractFencedCode('```ts\nlet a = 1;\nlet b = 2;'), 'let a = 1;\nlet b = 2;');
    });

    test('keeps blank lines and indentation', () {
      expect(extractFencedCode('```\n  if (x) {\n\n    y();\n  }\n```'), '  if (x) {\n\n    y();\n  }');
    });

    test('null without a fence', () {
      expect(extractFencedCode('Just prose, no code.'), isNull);
      expect(extractFencedCode('inline ```code``` only'), isNull);
    });
  });

  group('text ranges', () {
    const text = 'line one\nline two\nline three\n';

    test('offsetOf maps line/column and clamps', () {
      expect(offsetOf(text, 0, 0), 0);
      expect(offsetOf(text, 1, 5), 14);
      expect(offsetOf(text, 1, 99), 17); // end of "line two"
      expect(offsetOf(text, 9, 0), text.length);
    });

    test('offsetOf ignores a trailing CR', () {
      expect(offsetOf('ab\r\ncd', 0, 9), 2);
      expect(offsetOf('ab\r\ncd', 1, 1), 5);
    });

    test('slice and replace a multi-line selection', () {
      const range = LineRange(0, 5, 1, 4);
      expect(range.slice(text), 'one\nline');
      expect(range.replace(text, 'ONE\nLINE'), 'line ONE\nLINE two\nline three\n');
      expect(range.label, 'lines 1–2');
    });

    test('replace within one line', () {
      const range = LineRange(2, 5, 2, 10);
      expect(range.replace(text, '3'), 'line one\nline two\nline 3\n');
      expect(range.label, 'line 3');
      expect(range.isEmpty, isFalse);
      expect(const LineRange(1, 2, 1, 2).isEmpty, isTrue);
    });

    test('whole lines selected including the newline', () {
      const range = LineRange(1, 0, 2, 0);
      expect(range.slice(text), 'line two\n');
      final out = range.replace(text, matchTrailingNewline(range.slice(text), 'line 2'));
      expect(out, 'line one\nline 2\nline three\n');
    });

    test('matchTrailingNewline adds or strips one newline', () {
      expect(matchTrailingNewline('a\n', 'b'), 'b\n');
      expect(matchTrailingNewline('a', 'b\n'), 'b');
      expect(matchTrailingNewline('a\n', 'b\n'), 'b\n');
      expect(matchTrailingNewline('a', 'b'), 'b');
    });

    test('detectIndent', () {
      expect(detectIndent('a\n    b\n        c\n'), 4);
      expect(detectIndent('a\n  b\n    c\n'), 2);
      expect(detectIndent('no indentation'), 2);
    });
  });

  group('file classification', () {
    test('icons by extension and name', () {
      expect(fileVisual('lib/main.dart').icon, Icons.flutter_dash_rounded);
      expect(fileVisual('src/index.js').icon, Icons.javascript_rounded);
      expect(fileVisual('package.json').icon, Icons.data_object_rounded);
      expect(fileVisual('README.md').icon, Icons.article_rounded);
      expect(fileVisual('pubspec.yaml').icon, Icons.tune_rounded);
      expect(fileVisual('scripts/run.sh').icon, Icons.terminal_rounded);
      expect(fileVisual('assets/logo.PNG').icon, Icons.image_rounded);
      expect(fileVisual('Dockerfile').icon, Icons.inventory_2_rounded);
      expect(fileVisual('.gitignore').icon, Icons.call_split_rounded);
      expect(fileVisual('pubspec.lock').icon, Icons.lock_rounded);
      expect(fileVisual('LICENSE').icon, Icons.gavel_rounded);
      expect(fileVisual('notes').icon, Icons.insert_drive_file_outlined);
      expect(fileVisual('notes').color, isNull);
      expect(fileVisual('a.dart').color, isNotNull);
    });

    test('binary detection', () {
      expect(isBinaryPath('a/b/icon.png'), isTrue);
      expect(isBinaryPath('fonts/Inter.woff2'), isTrue);
      expect(isBinaryPath('lib/main.dart'), isFalse);
      expect(isBinaryPath('pubspec.lock'), isFalse);
      expect(isBinaryPath('Makefile'), isFalse);
      expect(looksBinaryContent('abc\u0000def'), isTrue);
      expect(looksBinaryContent('plain text'), isFalse);
    });

    test('path helpers', () {
      expect(fileName('a/b/c.dart'), 'c.dart');
      expect(dirName('a/b/c.dart'), 'a/b');
      expect(dirName('c.dart'), '');
      expect(extensionOf('a/.env'), '');
      expect(extensionOf('x.tar.gz'), 'gz');
      expect(ancestorDirs('a/b/c.dart'), ['a', 'a/b']);
      expect(ancestorDirs('c.dart'), isEmpty);
    });
  });

  group('FileTree', () {
    final tree = FileTree([
      'README.md',
      'lib/main.dart',
      'lib/src/b.dart',
      'lib/src/a.dart',
      'lib/app.dart',
      'test/main_test.dart',
      'Zeta.txt',
      'assets/Logo.png',
    ]);

    test('collapsed shows the root, directories first, case-insensitive', () {
      expect(tree.flatten({}).map((r) => r.path), ['assets', 'lib', 'test', 'README.md', 'Zeta.txt']);
      expect(tree.fileCount, 8);
    });

    test('expanding nests children with depth', () {
      final rows = tree.flatten({'lib', 'lib/src'});
      expect(rows.map((r) => r.toString()), [
        '▸ assets',
        '▸ lib',
        '  ▸ src',
        '    a.dart',
        '    b.dart',
        '  app.dart',
        '  main.dart',
        '▸ test',
        'README.md',
        'Zeta.txt',
      ]);
    });

    test('expanded child under a collapsed parent stays hidden', () {
      expect(tree.flatten({'lib/src'}).any((r) => r.path == 'lib/src/a.dart'), isFalse);
    });

    test('isDir', () {
      expect(tree.isDir('lib/src'), isTrue);
      expect(tree.isDir('lib/main.dart'), isFalse);
    });

    test('explorer paths merge staged additions', () {
      expect(explorerPaths(['a', 'b'], ['b', 'c']), ['a', 'b', 'c']);
    });
  });

  group('staged status', () {
    test('maps changes to statuses and marks parent folders', () {
      final changes = [
        const FileChange(path: 'lib/a.dart', before: 'x', after: 'y'),
        const FileChange(path: 'lib/new/b.dart', before: null, after: 'z'),
        const FileChange(path: 'old.txt', before: 'q', after: null),
      ];
      final s = stageStatuses(changes);
      expect(s['lib/a.dart'], StageStatus.modified);
      expect(s['lib/new/b.dart'], StageStatus.added);
      expect(s['old.txt'], StageStatus.deleted);
      expect(dirsWithChanges(s.keys), {'lib', 'lib/new'});
    });
  });

  group('new file paths', () {
    final tree = FileTree(['lib/main.dart', 'README.md']);
    final files = {'lib/main.dart', 'README.md'};

    test('normalises', () {
      expect(normalizeNewPath('  ./lib/x.dart '), 'lib/x.dart');
      expect(normalizeNewPath('/a.txt'), 'a.txt');
    });

    test('validates', () {
      expect(validateNewPath('lib/new.dart', tree, files), isNull);
      expect(validateNewPath('', tree, files), isNotNull);
      expect(validateNewPath('lib/', tree, files), isNotNull);
      expect(validateNewPath('lib/main.dart', tree, files), contains('exists'));
      expect(validateNewPath('lib', tree, files), contains('folder'));
      expect(validateNewPath('README.md/x', tree, files), contains('is a file'));
      expect(validateNewPath('a/../b', tree, files), isNotNull);
      expect(validateNewPath('a//b', tree, files), isNotNull);
    });
  });

  group('quick open ranking', () {
    final paths = [
      'lib/features/code/code_page.dart',
      'lib/features/changes/changes_page.dart',
      'lib/core/util/fuzzy.dart',
      'test/code_test.dart',
    ];

    test('empty query keeps order', () {
      expect(rankPaths('', paths).map((h) => h.path), paths);
    });

    test('file-name matches win and positions point into the full path', () {
      final hits = rankPaths('fuzzy', paths);
      expect(hits.first.path, 'lib/core/util/fuzzy.dart');
      final p = hits.first.path;
      expect(hits.first.positions.map((i) => p[i]).join(), 'fuzzy');
    });

    test('matches across directories', () {
      final hits = rankPaths('featcodepage', paths);
      expect(hits.first.path, 'lib/features/code/code_page.dart');
      expect(rankPaths('zzzq', paths), isEmpty);
    });
  });

  group('AI prompts', () {
    test('classifies questions vs edits', () {
      expect(classifyInstruction('Why is this slow?'), AiIntent.answer);
      expect(classifyInstruction('explain the retry loop'), AiIntent.answer);
      expect(classifyInstruction('Rename foo to bar'), AiIntent.edit);
      expect(classifyInstruction('add null checks'), AiIntent.edit);
      expect(AiQuickAction.explain.intent, AiIntent.answer);
      expect(AiQuickAction.refactor.intent, AiIntent.edit);
    });

    test('selection prompt includes file, region and the reply contract', () {
      const text = 'a\nb\nc\n';
      final prompt = buildAiPrompt(
        path: 'lib/x.dart',
        language: 'dart',
        fullText: text,
        instruction: 'uppercase',
        intent: AiIntent.edit,
        selection: const LineRange(1, 0, 1, 1),
      );
      expect(prompt, contains('File: lib/x.dart'));
      expect(prompt, contains('Selected region (line 2):\n````dart\nb\n````'));
      expect(prompt, contains('Instruction: uppercase'));
      expect(prompt, contains('ONLY the full replacement'));
    });

    test('whole-file edit asks for the complete file', () {
      final prompt = buildAiPrompt(
        path: 'notes.txt',
        language: 'plaintext',
        fullText: 'hello',
        instruction: 'fix typos',
        intent: AiIntent.edit,
      );
      expect(prompt, contains('````\nhello\n````'));
      expect(prompt, contains('complete updated file'));
    });

    test('token budget scales with region size', () {
      expect(aiMaxTokens(10), 4000);
      expect(aiMaxTokens(60000), 22048);
      expect(aiMaxTokens(1000000), 32000);
    });
  });
}
