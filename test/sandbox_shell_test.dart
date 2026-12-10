import 'package:flutter_test/flutter_test.dart';
import 'package:slash/sandbox/shell/shell.dart';
import 'package:slash/sandbox/vfs.dart';

MemoryVfs _repo() => MemoryVfs({
  'README.md': '# Demo\nA small project.\n',
  'lib/main.dart': "import 'src/app.dart';\n\nvoid main() {\n  runApp();\n}\n",
  'lib/src/app.dart': 'void runApp() {\n  print("hello");\n  // TODO: wire up\n}\n',
  'lib/src/util.dart': 'int add(int a, int b) => a + b;\n// TODO: more\n',
  'test/app_test.dart': 'void main() {}\n',
  'notes.txt': 'banana\napple\ncherry\napple\nbanana\napple\n',
  'nums.txt': '10\n2\n33\n4\n',
  '.gitignore': 'build/\n*.log\n',
  'build/out.js': 'console.log("TODO")\n',
  'debug.log': 'TODO in log\n',
  '.git/config': '[core]\nTODO\n',
});

void main() {
  late MemoryVfs fs;
  late SandboxShell sh;

  setUp(() {
    fs = _repo();
    sh = SandboxShell(fs);
  });

  Future<String> out(String cmd) async => (await sh.run(cmd)).stdout;

  group('quoting and variables', () {
    test('single, double and escaped quotes', () async {
      expect(
        await out(
          r"echo 'a  $HOME' "
          '"b  c" d\\ e',
        ),
        'a  \$HOME b  c d e\n',
      );
      expect(await out(r'X=world; echo "hello $X" "${X}s" \$X'), 'hello world worlds \$X\n');
      expect(await out(r"echo $'tab\there'"), 'tab\there\n');
      expect(await out(r'echo "a\"b" "c\\d" "e\$f"'), 'a"b c\\d e\$f\n');
      expect(await out("echo ''x\"\""), 'x\n');
    });

    test('empty quoted arguments are kept, empty unquoted vars vanish', () async {
      expect(await out(r'printf "[%s]" "" $NOPE x'), '[][x]');
    });

    test('exit status and parameter forms', () async {
      expect(await out(r'false; echo $?; true; echo $?'), '1\n0\n');
      expect(await out(r'echo ${UNSET:-fallback} ${#HOME}'), 'fallback 1\n');
      expect(
        await out(r'f=lib/main.dart; echo ${f%.dart} ${f##*/} ${f#lib/} ${f/main/app}'),
        'lib/main main.dart main.dart lib/app.dart\n',
      );
      expect(await out(r'v=abcdef; echo ${v:1:3} ${v^^}'), 'bcd ABCDEF\n');
    });

    test('word splitting of unquoted expansions', () async {
      expect(await out(r'L="a b  c"; for w in $L; do echo "<$w>"; done'), '<a>\n<b>\n<c>\n');
      expect(await out(r'L="a b"; for w in "$L"; do echo "<$w>"; done'), '<a b>\n');
    });

    test('prefix assignments are scoped to the command', () async {
      expect(await out(r'FOO=1 env | grep ^FOO=; echo "[$FOO]"'), 'FOO=1\n[]\n');
    });

    test('export and cd persist across runs', () async {
      await sh.run('export GREETING=hi; cd lib/src');
      expect(await out(r'echo $GREETING; pwd'), 'hi\n/lib/src\n');
      expect(sh.cwd, 'lib/src');
      expect(sh.env['GREETING'], 'hi');
      expect(await out('cd ..; pwd'), '/lib\n');
      expect(await out('cd -'), '/lib/src\n');
    });

    test('command substitution and arithmetic', () async {
      expect(await out(r'echo "files: $(ls lib/src | wc -l)"'), 'files: 2\n');
      expect(await out(r'echo `echo nested`'), 'nested\n');
      expect(await out(r'i=3; echo $((i * 2 + 1)) $((10 / 3)) $((2**10))'), '7 3 1024\n');
      expect(await out(r'n=0; while [ $n -lt 3 ]; do n=$((n+1)); done; echo $n'), '3\n');
    });

    test('brace expansion and tilde', () async {
      expect(await out('echo a{b,c}d {1..3}'), 'abd acd 1 2 3\n');
      expect(await out('echo ~'), '/\n');
      await sh.run('mkdir -p out/{x,y}');
      expect(await out('ls out'), 'x/\ny/\n');
    });

    test('comments and newlines', () async {
      expect(await out('echo a # ignored\n# whole line\necho b'), 'a\nb\n');
    });
  });

  group('control flow', () {
    test('&&, || and ;', () async {
      expect(await out('true && echo yes || echo no'), 'yes\n');
      expect(await out('false && echo yes || echo no'), 'no\n');
      expect(await out('false; echo after'), 'after\n');
    });

    test('if / elif / else', () async {
      expect(await out('if [ -f README.md ]; then echo file; else echo none; fi'), 'file\n');
      expect(await out('if test -d nope; then echo a; elif [[ -d lib ]]; then echo b; fi'), 'b\n');
    });

    test('for, while read, break and continue', () async {
      expect(await out('for f in lib/src/*.dart; do echo "\$f"; done'), 'lib/src/app.dart\nlib/src/util.dart\n');
      expect(await out('for i in 1 2 3 4; do [ \$i = 2 ] && continue; [ \$i = 4 ] && break; echo \$i; done'), '1\n3\n');
      expect(
        await out('sort -u notes.txt | while read -r line; do echo "- \$line"; done'),
        '- apple\n- banana\n- cherry\n',
      );
      expect(await out('for ((i=0; i<3; i++)); do printf %s \$i; done'), '012');
    });

    test('case statements', () async {
      const script =
          'for f in a.dart b.md c; do case "\$f" in\n'
          '  *.dart) echo "dart \$f";;\n'
          '  *.md|*.txt) echo "doc \$f" ;;\n'
          '  *) echo "other \$f";;\n'
          'esac; done';
      expect(await out(script), 'dart a.dart\ndoc b.md\nother c\n');
    });

    test('functions and subshells', () async {
      expect(await out(r'greet() { echo "hi $1"; }; greet bob'), 'hi bob\n');
      expect(await out('(cd lib && pwd); pwd'), '/lib\n/\n');
      expect(await out('{ echo a; echo b; } | wc -l'), '2\n');
    });

    test('set -e stops at the first failure', () async {
      final r = await sh.run('set -e; echo one; false; echo two');
      expect(r.stdout, 'one\n');
      expect(r.exitCode, 1);
    });

    test('exit sets the status', () async {
      final r = await sh.run('echo a; exit 3; echo b');
      expect(r.stdout, 'a\n');
      expect(r.exitCode, 3);
    });

    test('sh -c and bash scripts', () async {
      await fs.writeText('run.sh', 'echo "args: \$1 \$2"\n');
      expect(await out("bash -c 'echo inner; exit 4'; echo \$?"), 'inner\n4\n');
      expect(await out('sh run.sh x y'), 'args: x y\n');
    });

    test('syntax errors exit 2', () async {
      final r = await sh.run('if true; then echo');
      expect(r.exitCode, 2);
      expect(r.stderr, contains('syntax error'));
      final q = await sh.run('echo "unterminated');
      expect(q.exitCode, 2);
      expect((await sh.run('echo a | | b')).exitCode, 2);
    });
  });

  group('pipes and redirects', () {
    test('pipelines', () async {
      expect(await out('cat notes.txt | grep an | sort | uniq'), 'banana\n');
      expect(await out('echo hello | tr a-z A-Z'), 'HELLO\n');
    });

    test('> >> < and heredocs', () async {
      await sh.run('echo one > f.txt; echo two >> f.txt');
      expect(await fs.readText('f.txt'), 'one\ntwo\n');
      expect(await out('wc -l < f.txt'), '2\n');
      await sh.run("cat > g.txt <<'EOF'\nraw \$HOME\nEOF");
      expect(await fs.readText('g.txt'), 'raw \$HOME\n');
      await sh.run('cat > h.txt <<EOF\nhome \$HOME\nEOF');
      expect(await fs.readText('h.txt'), 'home /\n');
      expect(await out('cat <<< "here string"'), 'here string\n');
    });

    test('stderr redirects', () async {
      final r = await sh.run('cat missing 2>/dev/null; echo done');
      expect(r.stdout, 'done\n');
      expect(r.stderr, isEmpty);
      final r2 = await sh.run('cat missing 2>&1 | grep -c "No such"');
      expect(r2.stdout, '1\n');
      await sh.run('cat missing README.md &> both.txt');
      expect(await fs.readText('both.txt'), contains('No such file'));
      expect(await fs.readText('both.txt'), contains('# Demo'));
      await sh.run('ls nope 2> err.txt');
      expect(await fs.readText('err.txt'), "ls: cannot access 'nope': No such file or directory\n");
      expect((await sh.run('echo x > /dev/null')).stdout, isEmpty);
    });

    test('redirect to a missing directory fails cleanly', () async {
      final r = await sh.run('echo x > nodir/file.txt');
      expect(r.exitCode, 1);
      expect(r.stderr, contains('No such file or directory'));
    });

    test('combined output keeps the write order', () async {
      final r = await sh.run('echo out; echo err >&2; echo out2');
      expect(r.output, 'out\nerr\nout2\n');
    });
  });

  group('globbing', () {
    test('*, ? and ** against the vfs', () async {
      expect(await out('echo lib/*'), 'lib/main.dart lib/src\n');
      expect(await out('echo lib/src/?pp.dart'), 'lib/src/app.dart\n');
      expect(await out('echo **/*.dart'), 'lib/main.dart lib/src/app.dart lib/src/util.dart test/app_test.dart\n');
      expect(await out('cd lib; echo ../*.md'), '../README.md\n');
    });

    test('no match keeps the pattern; quotes disable globbing', () async {
      expect(await out('echo *.nothing'), '*.nothing\n');
      expect(await out('echo "*.md"'), '*.md\n');
    });

    test('hidden files need an explicit dot', () async {
      expect(await out('echo .git*'), '.git .gitignore\n');
      expect(await out('echo *ignore'), '*ignore\n');
    });
  });

  group('jail', () {
    test('.. never escapes the root', () async {
      expect(await out('cd ../../..; pwd'), '/\n');
      final r = await sh.run('cat ../../etc/passwd');
      expect(r.exitCode, 1);
      expect(r.stderr, 'cat: ../../etc/passwd: No such file or directory\n');
      expect(await out('cd lib; cat ../../../README.md | head -1'), '# Demo\n');
      expect(await out('ls /'), contains('lib/'));
    });

    test('rm refuses the root', () async {
      final r = await sh.run('rm -rf /');
      expect(r.exitCode, 1);
      expect(await fs.exists('README.md'), isTrue);
    });
  });

  group('file commands', () {
    test('ls flags', () async {
      expect(await out('ls'), 'README.md\nbuild/\ndebug.log\nlib/\nnotes.txt\nnums.txt\ntest/\n');
      expect(await out('ls -a lib'), './\n../\nmain.dart\nsrc/\n');
      expect(await out('ls -A'), contains('.gitignore\n'));
      expect(await out('ls -1 lib/src'), 'app.dart\nutil.dart\n');
      expect(
        await out('ls -l lib'),
        matches(RegExp(r'^-rw-r--r-- 1 user user +\d+ .+ main\.dart\ndrwxr-xr-x .+ src/\n$')),
      );
      expect(await out('ls -R lib'), 'lib:\nmain.dart\nsrc/\n\nlib/src:\napp.dart\nutil.dart\n');
      final r = await sh.run('ls nope');
      expect(r.exitCode, 2);
    });

    test('tree', () async {
      expect(
        await out('tree lib'),
        'lib\n├── main.dart\n└── src\n    ├── app.dart\n    └── util.dart\n\n1 directory, 3 files\n',
      );
      expect(await out('tree -L 1 lib'), 'lib\n├── main.dart\n└── src\n\n1 directory, 1 file\n');
      expect(await out('tree -a'), isNot(contains('config')));
    });

    test('mkdir, touch, cp, mv, rm, rmdir', () async {
      expect((await sh.run('mkdir a/b')).exitCode, 1);
      await sh.run('mkdir -p a/b && touch a/b/c.txt && cp a/b/c.txt a/d.txt && mv a/d.txt a/e.txt');
      expect(await out('find a -type f'), 'a/b/c.txt\na/e.txt\n');
      expect((await sh.run('cp a b2')).stderr, contains('-r not specified'));
      await sh.run('cp -r a b2');
      expect(await fs.exists('b2/b/c.txt'), isTrue);
      expect((await sh.run('rm a')).stderr, "rm: cannot remove 'a': Is a directory\n");
      expect((await sh.run('rmdir a')).stderr, contains('Directory not empty'));
      await sh.run('rm -r a');
      expect(await fs.exists('a'), isFalse);
      expect((await sh.run('rm -f nothing')).exitCode, 0);
      expect((await sh.run('rm nothing')).exitCode, 1);
      await sh.run('mv b2 lib');
      expect(await fs.exists('lib/b2/b/c.txt'), isTrue);
      expect((await sh.run('ln -s a b')).exitCode, 1);
    });

    test('basename, dirname, realpath, stat, du, file', () async {
      expect(await out('basename lib/src/app.dart .dart; dirname lib/src/app.dart'), 'app\nlib/src\n');
      expect(await out('(cd lib; realpath src/../main.dart)'), '/lib/main.dart\n');
      expect(await out('stat -c "%n %s" nums.txt'), 'nums.txt 10\n');
      expect(
        await out('du -sb lib'),
        '${(await fs.readText('lib/main.dart'))!.length + (await fs.readText('lib/src/app.dart'))!.length + (await fs.readText('lib/src/util.dart'))!.length}\tlib\n',
      );
      await fs.writeBytes('bin.dat', [0, 1, 2]);
      expect(await out('file README.md bin.dat lib'), 'README.md: ASCII text\nbin.dat: data\nlib: directory\n');
    });
  });

  group('text commands', () {
    test('cat -n, head, tail', () async {
      expect(await out('cat -n nums.txt'), '     1\t10\n     2\t2\n     3\t33\n     4\t4\n');
      expect(await out('head -n 2 notes.txt'), 'banana\napple\n');
      expect(await out('head -2 notes.txt'), 'banana\napple\n');
      expect(await out('tail -n 2 notes.txt'), 'banana\napple\n');
      expect(await out('tail -n +5 notes.txt'), 'banana\napple\n');
      expect(await out('head -n 1 README.md nums.txt'), '==> README.md <==\n# Demo\n\n==> nums.txt <==\n10\n');
    });

    test('wc', () async {
      expect(await out('wc -l notes.txt'), '6 notes.txt\n');
      expect(await out('cat notes.txt | wc -l'), '6\n');
      expect(await out('echo "a b c" | wc -w'), '3\n');
    });

    test('sort | uniq -c', () async {
      expect(await out('sort notes.txt | uniq -c'), '      3 apple\n      2 banana\n      1 cherry\n');
      expect(await out('sort notes.txt | uniq -c | sort -rn | head -1'), '      3 apple\n');
      expect(await out('sort -n nums.txt'), '2\n4\n10\n33\n');
      expect(await out('sort -rn nums.txt | head -1'), '33\n');
      expect(await out('printf "b 2\\na 3\\nc 1\\n" | sort -k2 -n'), 'c 1\nb 2\na 3\n');
      expect(await out('sort -u notes.txt'), 'apple\nbanana\ncherry\n');
      expect(await out('uniq -d notes.txt'), '');
    });

    test('cut and tr', () async {
      expect(await out('echo a:b:c | cut -d: -f2,3'), 'b:c\n');
      expect(await out('echo hello | cut -c1-3'), 'hel\n');
      expect(await out('echo "a  b   c" | tr -s " "'), 'a b c\n');
      expect(await out('echo hello | tr -d l'), 'heo\n');
      expect(await out("echo abc | tr '[:lower:]' '[:upper:]'"), 'ABC\n');
    });

    test('echo and printf', () async {
      expect(await out('echo -n x; echo -e "a\\tb"'), 'xa\tb\n');
      expect(await out('printf "%s=%d\\n" a 1 b 2'), 'a=1\nb=2\n');
      expect(await out('printf "%5s|%-3s|%03d|%.2f\\n" x y 7 3.14159'), '    x|y  |007|3.14\n');
      expect(await out(r'printf "%b" "x\ny"'), 'x\ny');
    });

    test('tee, seq, xargs', () async {
      expect(await out('echo hi | tee t.txt'), 'hi\n');
      expect(await fs.readText('t.txt'), 'hi\n');
      expect(await out('seq 3'), '1\n2\n3\n');
      expect(await out('seq 3 | tac'), '3\n2\n1\n');
      expect(await out('seq 2 2 6'), '2\n4\n6\n');
      expect(await out('seq 3 | xargs echo'), '1 2 3\n');
      expect(await out('seq 4 | xargs -n 2 echo'), '1 2\n3 4\n');
      expect(await out('ls lib/src | xargs -I {} echo file:{}'), 'file:app.dart\nfile:util.dart\n');
      expect(await out('find lib -name "*.dart" | xargs grep -l TODO'), 'lib/src/app.dart\nlib/src/util.dart\n');
      expect((await sh.run('echo x | xargs false')).exitCode, 123);
    });

    test('diff', () async {
      await fs.writeText('a.txt', 'one\ntwo\nthree\n');
      await fs.writeText('b.txt', 'one\nTWO\nthree\nfour\n');
      final r = await sh.run('diff -u a.txt b.txt');
      expect(r.exitCode, 1);
      expect(r.stdout, '--- a.txt\n+++ b.txt\n@@ -1,3 +1,4 @@\n one\n-two\n+TWO\n three\n+four\n');
      expect(await out('diff a.txt b.txt'), '2c2\n< two\n---\n> TWO\n3a4\n> four\n');
      expect((await sh.run('diff a.txt a.txt')).exitCode, 0);
      expect(await out('diff -q a.txt b.txt'), 'Files a.txt and b.txt differ\n');
      expect((await sh.run('diff a.txt nope.txt')).exitCode, 2);
    });

    test('diff -u splits far-apart changes into hunks', () async {
      final a = List.generate(20, (i) => 'line $i').join('\n');
      final b = a.replaceFirst('line 1\n', 'LINE 1\n').replaceFirst('line 18', 'LINE 18');
      await fs.writeText('a.txt', '$a\n');
      await fs.writeText('b.txt', '$b\n');
      final r = await out('diff -u a.txt b.txt');
      expect(RegExp('^@@', multiLine: true).allMatches(r).length, 2);
      expect(r, contains('@@ -1,5 +1,5 @@'));
      expect(r, contains('@@ -16,5 +16,5 @@'));
    });
  });

  group('grep', () {
    test('basic flags', () async {
      expect(await out('grep apple notes.txt'), 'apple\napple\napple\n');
      expect(await out('grep -c apple notes.txt'), '3\n');
      expect(await out('grep -n cherry notes.txt'), '3:cherry\n');
      expect(await out('grep -v a notes.txt'), 'cherry\n');
      expect(await out('grep -i DEMO README.md'), '# Demo\n');
      expect(await out('grep -w app lib/main.dart'), "import 'src/app.dart';\n");
      expect(await out('grep -o "a[a-z]*e" notes.txt | head -1'), 'apple\n');
      expect(await out('grep -x apple notes.txt | wc -l'), '3\n');
    });

    test('exit codes', () async {
      expect((await sh.run('grep zebra notes.txt')).exitCode, 1);
      expect((await sh.run('grep apple notes.txt')).exitCode, 0);
      expect((await sh.run('grep apple nope.txt')).exitCode, 2);
      expect((await sh.run('grep -q apple notes.txt')).stdout, isEmpty);
    });

    test('recursive search skips .git and binaries', () async {
      await fs.writeBytes('lib/blob.bin', [0, 84, 79, 68, 79]);
      expect(
        await out('grep -rn TODO lib'),
        'lib/src/app.dart:3:  // TODO: wire up\nlib/src/util.dart:2:// TODO: more\n',
      );
      expect(await out('grep -rl TODO .'), './build/out.js\n./debug.log\n./lib/src/app.dart\n./lib/src/util.dart\n');
      expect(await out('grep -rl TODO'), 'build/out.js\ndebug.log\nlib/src/app.dart\nlib/src/util.dart\n');
      expect(await out('grep -rL TODO lib'), 'lib/main.dart\n');
      expect(await out('grep -r --include="*.dart" -l TODO .'), './lib/src/app.dart\n./lib/src/util.dart\n');
      expect(await out('grep -r --exclude-dir=src -l TODO .'), './build/out.js\n./debug.log\n');
    });

    test('regex dialects', () async {
      expect(await out(r'grep "^\(ap\|ch\)" notes.txt | sort -u'), 'apple\ncherry\n');
      expect(await out('grep -E "^(ap|ch)" notes.txt | sort -u'), 'apple\ncherry\n');
      expect(await out('grep -F "a + b" lib/src/util.dart'), 'int add(int a, int b) => a + b;\n');
      expect(await out('grep -c "[[:digit:]]" nums.txt'), '4\n');
      expect(await out('grep -e banana -e cherry notes.txt | sort -u'), 'banana\ncherry\n');
    });

    test('context lines', () async {
      expect(await out('grep -A1 cherry notes.txt'), 'cherry\napple\n');
      expect(await out('grep -B1 cherry notes.txt'), 'apple\ncherry\n');
      expect(await out('grep -n -C1 cherry notes.txt'), '2-apple\n3:cherry\n4-apple\n');
      expect(await out('grep -A0 banana notes.txt'), 'banana\n--\nbanana\n');
    });

    test('stdin and multiple files', () async {
      expect(await out('cat notes.txt | grep -c an'), '2\n');
      expect(await out('grep -H 10 nums.txt'), 'nums.txt:10\n');
      expect(
        await out('grep TODO lib/src/app.dart lib/src/util.dart'),
        'lib/src/app.dart:  // TODO: wire up\nlib/src/util.dart:// TODO: more\n',
      );
    });

    test('rg respects .gitignore and default skips', () async {
      expect(await out('rg TODO'), 'lib/src/app.dart:3:  // TODO: wire up\nlib/src/util.dart:2:// TODO: more\n');
      expect(await out('rg -l todo'), 'lib/src/app.dart\nlib/src/util.dart\n');
      expect(await out('rg -l -s todo; echo \$?'), '1\n');
      expect(await out('rg -t dart -c TODO lib'), 'lib/src/app.dart:1\nlib/src/util.dart:1\n');
      expect(await out('rg TODO lib/src/util.dart'), '2:// TODO: more\n');
      expect(await out('rg --files lib'), 'lib/main.dart\nlib/src/app.dart\nlib/src/util.dart\n');
      expect(await out('rg -g "!*util*" -l TODO'), 'lib/src/app.dart\n');
    });
  });

  group('sed', () {
    test('substitution flags, groups and delimiters', () async {
      expect(await out('echo aaa | sed s/a/b/'), 'baa\n');
      expect(await out('echo aaa | sed s/a/b/g'), 'bbb\n');
      expect(await out('echo aaa | sed s/a/b/2'), 'aba\n');
      expect(await out('echo Hello | sed s/hello/bye/I'), 'bye\n');
      expect(await out(r'echo "foo bar" | sed "s/\(foo\) \(bar\)/\2 \1/"'), 'bar foo\n');
      expect(await out(r'echo "foo bar" | sed -E "s/(\w+) (\w+)/\2-\1 [&]/"'), 'bar-foo [foo bar]\n');
      expect(await out('echo /usr/lib | sed "s|/usr|/opt|"'), '/opt/lib\n');
      expect(await out(r'echo abc | sed "s/b/\U&/"'), 'aBc\n');
    });

    test('-n with p, line ranges and regex ranges', () async {
      expect(await out("sed -n '2,3p' notes.txt"), 'apple\ncherry\n');
      expect(await out("sed -n '\$p' notes.txt"), 'apple\n');
      expect(await out("sed -n '/cherry/,/banana/p' notes.txt"), 'cherry\napple\nbanana\n');
      expect(await out("sed '2,5d' notes.txt"), 'banana\napple\n');
      expect(await out("sed '/apple/d' notes.txt"), 'banana\ncherry\nbanana\n');
      expect(await out("sed -n '/apple/!p' notes.txt"), 'banana\ncherry\nbanana\n');
      expect(await out("sed -n '3{p;q}' notes.txt"), 'cherry\n');
      expect(await out("sed -e 's/a/A/' -e 's/n/N/' notes.txt | head -1"), 'bANana\n');
      expect(await out('sed = nums.txt | head -2'), '1\n10\n');
    });

    test('-i edits in place, including append/insert', () async {
      await sh.run("sed -i 's/runApp/startApp/g' lib/main.dart lib/src/app.dart");
      expect(await fs.readText('lib/main.dart'), contains('  startApp();'));
      expect(await fs.readText('lib/src/app.dart'), startsWith('void startApp()'));
      await sh.run("sed -i '1i // header' nums.txt");
      await sh.run("sed -i '\$a // footer' nums.txt");
      await sh.run("sed -i '/^33\$/c thirty-three' nums.txt");
      expect(await fs.readText('nums.txt'), '// header\n10\n2\nthirty-three\n4\n// footer\n');
      await sh.run("sed -i '' -e '2,3d' nums.txt");
      expect(await fs.readText('nums.txt'), '// header\nthirty-three\n4\n// footer\n');
    });

    test('preserves a missing final newline', () async {
      await fs.writeText('nonl.txt', 'a\nb');
      await sh.run("sed -i 's/b/c/' nonl.txt");
      expect(await fs.readText('nonl.txt'), 'a\nc');
    });

    test('bad scripts fail', () async {
      final r = await sh.run("sed 's/a/b' notes.txt");
      expect(r.exitCode, isNonZero);
      expect(r.stderr, contains('sed:'));
    });
  });

  group('find', () {
    test('names, types, depth and negation', () async {
      expect(await out('find lib'), 'lib\nlib/main.dart\nlib/src\nlib/src/app.dart\nlib/src/util.dart\n');
      expect(
        await out('find . -name "*.dart" -type f'),
        './lib/main.dart\n./lib/src/app.dart\n./lib/src/util.dart\n./test/app_test.dart\n',
      );
      expect(await out('find lib -type d'), 'lib\nlib/src\n');
      expect(await out('find . -maxdepth 1 -type d'), '.\n./.git\n./build\n./lib\n./test\n');
      expect(await out('find lib -not -name "*.dart"'), 'lib\nlib/src\n');
      expect(await out('find lib ! -name "*.dart" -type d'), 'lib\nlib/src\n');
      expect(await out('find lib -iname "MAIN.DART"'), 'lib/main.dart\n');
      expect(await out('find . -path "*src*" -name "u*"'), './lib/src/util.dart\n');
      expect(await out('find . -name .git -prune -o -name config -print'), '');
      expect(
        await out('find . \\( -name "*.md" -o -name "*.txt" \\) -type f | sort'),
        './README.md\n./notes.txt\n./nums.txt\n',
      );
    });

    test('-exec and -delete', () async {
      expect(await out('find lib/src -name "*.dart" -exec wc -l {} \\;'), '4 lib/src/app.dart\n2 lib/src/util.dart\n');
      expect(
        await out('find lib/src -name "*.dart" -exec grep -c TODO {} +'),
        'lib/src/app.dart:1\nlib/src/util.dart:1\n',
      );
      await sh.run('find . -name "*.log" -delete');
      expect(await fs.exists('debug.log'), isFalse);
      expect((await sh.run('find nope')).exitCode, 1);
    });
  });

  group('misc builtins', () {
    test('test / [ ]', () async {
      expect(await out('[ -d lib ] && echo dir; [ -e nope ] || echo missing'), 'dir\nmissing\n');
      expect(await out('[ 3 -gt 2 ] && [ "a" = "a" ] && [ -n x ] && [ -z "" ] && echo ok'), 'ok\n');
      expect(await out('[[ lib/main.dart == *.dart && -f README.md ]] && echo glob'), 'glob\n');
      expect((await sh.run('[ 1 -eq')).exitCode, 2);
    });

    test('which, env, unset, help', () async {
      expect(await out('which grep'), '/usr/bin/grep\n');
      expect((await sh.run('which nonesuch')).exitCode, 1);
      expect(await out('X=1; export X; unset X; echo "[\$X]"'), '[]\n');
      expect(await out('help'), contains('grep'));
      expect(await out('/usr/bin/echo works'), 'works\n');
    });

    test('date formats', () async {
      expect(await out('date -d 2024-01-02T03:04:05 +%Y-%m-%d_%H:%M'), '2024-01-02_03:04\n');
    });
  });

  group('shell integration', () {
    test('command not found is 127', () async {
      final r = await sh.run('frobnicate --now');
      expect(r.exitCode, 127);
      expect(r.stderr, 'sh: frobnicate: command not found\n');
    });

    test('fallback hook receives unknown commands', () async {
      sh.fallback = (ctx, args) async {
        ctx.stdout.writeln('native: ${args.join(' ')} in ${ctx.cwd}');
        return 5;
      };
      await sh.run('cd lib');
      final r = await sh.run('flutter test --x');
      expect(r.stdout, 'native: flutter test --x in lib\n');
      expect(r.exitCode, 5);
    });

    test('register overrides builtins and gets stdin', () async {
      sh.register('git', (ctx, args) async {
        ctx.stdout.write('git ${args.join(' ')}\n');
        return 0;
      });
      sh.register('cat', (ctx, args) async {
        ctx.stdout.write('custom:${ctx.stdin}');
        return 0;
      });
      expect(await out('git status --short'), 'git status --short\n');
      expect(await out('echo piped | cat'), 'custom:piped\n');
      expect(sh.commandNames, containsAll(['git', 'grep', 'sed']));
    });

    test('extraCommands from the constructor', () async {
      final s = SandboxShell(
        fs,
        cwd: 'lib',
        extraCommands: {
          'hello': (ctx, args) async {
            ctx.stdout.writeln('hello from ${ctx.resolve('.')}');
            return 0;
          },
        },
      );
      expect((await s.run('hello')).stdout, 'hello from lib\n');
    });

    test('command errors use coreutils wording', () async {
      final r = await sh.run('head nope.txt');
      expect(r.stderr, 'head: nope.txt: No such file or directory\n');
      expect((await sh.run('ls --bogus')).stderr, "ls: unrecognized option '--bogus'\n");
      expect((await sh.run('cd notes.txt')).stderr, 'cd: notes.txt: Not a directory\n');
    });

    test('timeout returns 124', () async {
      final r = await sh.run('while true; do :; done', timeout: const Duration(milliseconds: 200));
      expect(r.exitCode, 124);
      expect(r.stderr, contains('timed out'));
      final s = await sh.run('sleep 5', timeout: const Duration(milliseconds: 100));
      expect(s.exitCode, 124);
      expect((await sh.run('echo still works')).stdout, 'still works\n');
    });

    test('cancel stops a running command', () async {
      final future = sh.run('sleep 10');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      sh.cancel();
      final r = await future;
      expect(r.exitCode, 130);
    });

    test('output is truncated at maxOutput', () async {
      final r = await sh.run('seq 100000', maxOutput: 1000);
      expect(r.truncated, isTrue);
      expect(r.stdout.length, lessThan(1200));
      expect(r.stdout, contains('output truncated'));
      final small = await sh.run('echo hi', maxOutput: 1000);
      expect(small.truncated, isFalse);
    });

    test('host absolute paths map into the workspace', () async {
      expect(resolveDemo(), isTrue);
    });
  });
}

/// The in-memory vfs has no host root, so `/lib` is simply the workspace path.
bool resolveDemo() {
  final ctx = ShellContext(fs: MemoryVfs(), cwd: 'a/b', env: {}, stdout: NullSink(), stderr: NullSink());
  return ctx.resolve('../../../x') == 'x' && ctx.resolve('/lib') == 'lib';
}
