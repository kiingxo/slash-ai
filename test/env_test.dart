import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:slash/env/command_policy.dart';
import 'package:slash/env/environment.dart';
import 'package:slash/sandbox/checkout.dart';
import 'package:slash/sandbox/gitignore.dart';
import 'package:slash/sandbox/vfs.dart';

void main() {
  group('classifyCommand', () {
    test('reads', () {
      for (final c in [
        'ls -la /var/www',
        'journalctl -u nginx -n 100 --no-pager',
        'docker ps -a',
        'docker logs --tail 50 api',
        'systemctl status nginx',
        'df -h && free -m',
        'cat /etc/nginx/nginx.conf | grep server_name',
        'git log --oneline -5',
        'curl -sI https://example.com',
        'sudo journalctl -n 20',
        'nginx -t',
        'ps aux | sort -k3 -nr | head',
        'grep -rn error /var/log/app 2>&1',
        'ls >/dev/null',
        'systemctl --failed --no-pager || true',
        '# security check (read-only)',
      ]) {
        expect(classifyCommand(c), CommandClass.readOnly, reason: c);
      }
    });

    test('changes', () {
      for (final c in [
        'systemctl restart nginx',
        'docker restart api',
        'echo hi > /etc/motd',
        'sed -i s/a/b/ file',
        'apt install htop',
        'npm install',
        'python3 manage.py migrate',
        'curl -X POST https://example.com',
        'git pull',
        'touch x',
        'ls; systemctl reload nginx',
        r'echo $(whoami)',
        'find . -name "*.log" -delete',
        'docker compose up -d',
        'systemctl --now enable nginx',
        '# note\nrm -rf /tmp/x',
      ]) {
        expect(classifyCommand(c), isNot(CommandClass.readOnly), reason: c);
      }
    });

    test('destructive', () {
      for (final c in ['rm -rf /var/lib/app', 'sudo reboot', 'docker system prune -af', 'DROP TABLE users;', 'git push --force', 'dd if=/dev/zero of=/dev/sda', 'docker rm -f api']) {
        expect(classifyCommand(c), CommandClass.destructive, reason: c);
      }
    });

    test('policies', () {
      expect(ExecPolicy.autoReadOnly.needsApproval(CommandClass.readOnly), isFalse);
      expect(ExecPolicy.autoReadOnly.needsApproval(CommandClass.mutating), isTrue);
      expect(ExecPolicy.trusted.needsApproval(CommandClass.mutating), isFalse);
      expect(ExecPolicy.trusted.needsApproval(CommandClass.destructive), isTrue);
      expect(ExecPolicy.askAll.needsApproval(CommandClass.readOnly), isTrue);
    });
  });

  group('applyEdit', () {
    test('replaces a unique match', () {
      expect(applyEdit('a\nb\nc', 'b', 'B'), 'a\nB\nc');
    });
    test('refuses ambiguous and missing matches', () {
      expect(() => applyEdit('x x', 'x', 'y'), throwsA(isA<EnvException>()));
      expect(() => applyEdit('abc', 'zzz', 'y'), throwsA(isA<EnvException>()));
      expect(applyEdit('x x', 'x', 'y', all: true), 'y y');
    });
    test('tolerates CRLF files', () {
      expect(applyEdit('a\r\nb\r\n', 'a\nb', 'c\nd'), 'c\r\nd\r\n');
    });
  });

  group('ChangeJournal', () {
    test('keeps the first original per path for a session', () {
      final j = ChangeJournal()
        ..record(JournalEntry(path: 'a', before: '1', after: '2', at: DateTime(2026), sessionId: 's'))
        ..record(JournalEntry(path: 'a', before: '2', after: '3', at: DateTime(2026), sessionId: 's'))
        ..record(JournalEntry(path: 'b', before: null, after: 'x', at: DateTime(2026), sessionId: 'other'));
      expect(j.originals(sessionId: 's'), {'a': '1'});
      final round = ChangeJournal.fromJson(jsonDecode(jsonEncode(j.toJson())));
      expect(round.entries.length, 3);
      expect(round.entries.last.before, isNull);
    });
  });

  group('GitIgnore', () {
    final ig = GitIgnore()..addFile('', 'build/\n*.log\n!keep.log\n/secret.txt\nnode_modules\ndocs/**/*.tmp\n');
    test('matches', () {
      expect(ig.ignores('build/app.js'), isTrue);
      expect(ig.ignores('a/build/x'), isTrue);
      expect(ig.ignores('err.log'), isTrue);
      expect(ig.ignores('keep.log'), isFalse);
      expect(ig.ignores('secret.txt'), isTrue);
      expect(ig.ignores('sub/secret.txt'), isFalse);
      expect(ig.ignores('web/node_modules/x/y.js'), isTrue);
      expect(ig.ignores('docs/a/b/c.tmp'), isTrue);
      expect(ig.ignores('.git/HEAD'), isTrue);
      expect(ig.ignores('lib/main.dart'), isFalse);
    });
  });

  group('MemoryVfs', () {
    test('jails paths at the root', () async {
      final fs = MemoryVfs({'a/b.txt': 'hi'});
      expect(VfsPath.resolve('a', '../../../etc/passwd'), 'etc/passwd');
      expect(await fs.readText('/a/../a/b.txt'), 'hi');
      await fs.writeText('x/y/z.txt', 'z');
      expect((await fs.list('x')).single.isDir, isTrue);
      await fs.rename('x', 'w');
      expect(await fs.readText('w/y/z.txt'), 'z');
      expect(() => fs.delete('w'), throwsA(isA<VfsException>()));
      expect(await fs.delete('w', recursive: true), isTrue);
      final all = await fs.walk('').map((e) => e.path).toList();
      expect(all, ['a', 'a/b.txt']);
    });
  });

  test('tarball round trip strips the top folder', () {
    final packed = packTarGz({'owner-repo-abc/lib/a.dart': utf8.encode('x'), 'owner-repo-abc/README.md': utf8.encode('r')});
    final files = extractTarGz(packed);
    expect(files.keys.toSet(), {'lib/a.dart', 'README.md'});
    expect(extractTarGzFlat(packTarGz({'./a/b.txt': utf8.encode('1')})).keys, ['a/b.txt']);
  });
}
