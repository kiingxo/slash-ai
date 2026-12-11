import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:slash/features/ops/ops_logic.dart';
import 'package:slash/ops/containers.dart';
import 'package:slash/ops/models.dart';
import 'package:slash/ops/parsers.dart';

void main() {
  group('container inspect', () {
    const compose = '''[{
      "RestartCount": 2,
      "State": {"StartedAt": "2026-12-10T08:00:00.123Z"},
      "Config": {
        "Env": ["PATH=/usr/bin", "DB_URL=postgres://u:p@db/app?x=1", "EMPTY"],
        "Labels": {
          "com.docker.compose.project": "shop",
          "com.docker.compose.service": "api",
          "com.docker.compose.project.working_dir": "/srv/shop it's",
          "com.docker.compose.project.config_files": "/srv/shop/compose.yml,/srv/shop/compose.prod.yml"
        }
      },
      "Mounts": [{"Source": "/srv/shop/data", "Destination": "/data"}]
    }]''';

    test('reads env, compose labels and mounts', () {
      final d = parseInspect(compose);
      expect(d.env.map((e) => e.key), ['DB_URL', 'EMPTY', 'PATH']);
      expect(d.env.first.value, 'postgres://u:p@db/app?x=1');
      expect(d.restartCount, 2);
      expect(d.startedAt, isNotNull);
      expect(d.canRedeploy, isTrue);
      expect(d.configFiles, hasLength(2));
      expect(d.mounts.single.value, '/data');
    });

    test('redeploy pulls and recreates only that service, quoted', () {
      final cmd = redeployCommand(parseInspect(compose));
      expect(cmd, startsWith("cd '/srv/shop it'\\''s' && docker compose -p 'shop'"));
      expect(cmd, contains("-f '/srv/shop/compose.yml' -f '/srv/shop/compose.prod.yml'"));
      expect(cmd, contains("pull 'api' && "));
      expect(cmd, endsWith("up -d --no-deps 'api'"));
    });

    test('plain containers cannot be redeployed', () {
      final d = parseInspect('[{"Config": {"Env": [], "Labels": null}, "State": {"StartedAt": "0001-01-01T00:00:00Z"}}]');
      expect(d.canRedeploy, isFalse);
      expect(d.startedAt, isNull);
      expect(() => redeployCommand(d), throwsStateError);
    });

    test('env file commands quote the folder and keep a backup', () {
      final d = parseInspect(compose);
      expect(envReadCommand(d), contains("'/srv/shop it'\\''s/.env'"));
      final w = envWriteCommand(d);
      expect(w, contains('.env.slash.bak'));
      expect(w, contains('cp -p'));
      expect(w, contains('sudo -n tee'));
      expect(applyEnvCommand(d), endsWith("up -d --no-deps --force-recreate 'api'"));
    });

    test('env file commands read, back up and write a real file', () async {
      final dir = await Directory.systemTemp.createTemp('slash env');
      addTearDown(() => dir.delete(recursive: true));
      final d = parseInspect(compose.replaceAll('/srv/shop it\'s', dir.path));
      Future<ProcessResult> sh(String cmd, [String? input]) async {
        final p = await Process.start('sh', ['-c', cmd]);
        if (input != null) p.stdin.write(input);
        await p.stdin.close();
        final out = await p.stdout.transform(utf8.decoder).join();
        final err = await p.stderr.transform(utf8.decoder).join();
        return ProcessResult(p.pid, await p.exitCode, out, err);
      }

      expect((await sh(envReadCommand(d))).exitCode, 3);
      final env = File('${dir.path}/.env')..writeAsStringSync('A=1\n');
      await Process.run('chmod', ['640', env.path]);
      expect((await sh(envReadCommand(d))).stdout, 'A=1\n');
      final w = await sh(envWriteCommand(d), 'A=2\nB=3\n');
      expect(w.exitCode, 0, reason: '${w.stderr}');
      expect(env.readAsStringSync(), 'A=2\nB=3\n');
      expect(File('${dir.path}/.env.slash.bak').readAsStringSync(), 'A=1\n');
      expect((await Process.run('stat', ['-f', '%Lp', env.path])).stdout.toString().trim(), '640');
    }, skip: !Platform.isMacOS);

    test('env lines are checked and diffed by key', () {
      const before = '# db\nDB_URL=postgres://a\nexport TOKEN="x=y"\nOLD=1\n';
      const after = '# db\nDB_URL=postgres://b\nexport TOKEN="x=y"\nNEW=2\n\n';
      expect(envLineErrors(after), isEmpty);
      expect(envLineErrors('OK=1\nnot a line\n 2BAD=x'), [2, 3]);
      expect(envEntries(before)['TOKEN'], '"x=y"');
      final d = envDiff(before, after);
      expect(d.added, ['NEW']);
      expect(d.removed, ['OLD']);
      expect(d.changed, ['DB_URL']);
    });

    test('refuses unsafe names', () {
      expect(() => inspectCommand('x; rm -rf /'), throwsArgumentError);
    });
  });

  group('saved snapshot', () {
    test('survives a JSON round trip', () {
      final snap = ServerSnapshot(
        at: DateTime.utc(2026, 12, 11, 9, 41),
        hostname: 'web-1',
        os: 'Ubuntu 24.04',
        uptime: '3 days',
        cores: 4,
        load1: 1.5,
        load5: 1.2,
        load15: 0.9,
        memUsedMb: 2048,
        memTotalMb: 8192,
        diskUsedKb: 100,
        diskTotalKb: 400,
        diskPercent: 25,
        hasDocker: true,
        hasSystemd: true,
        containers: const [ContainerInfo(id: 'a1', name: 'api', image: 'api:1', status: 'Up', state: 'running')],
        services: const [ServiceInfo(name: 'nginx', active: 'failed', sub: 'failed', description: 'web')],
        processes: const [ProcessInfo(pid: 7, command: 'node', cpu: 12.5, memory: 3)],
      );
      final back = ServerSnapshot.tryFromJson(snap.toJson())!;
      expect(back.at, snap.at);
      expect(back.hostname, 'web-1');
      expect(back.cpuPercent, snap.cpuPercent);
      expect(back.containers.single.name, 'api');
      expect(back.failedServices.single.name, 'nginx');
      expect(back.processes.single.cpu, 12.5);
      expect(back.alerts, snap.alerts);
    });

    test('a light probe updates numbers and keeps what runs on the box', () {
      final full = ServerSnapshot.tryFromJson({
        'at': '2026-12-11T09:00:00Z',
        'hostname': 'web-1',
        'os': 'Ubuntu',
        'uptime': '3 days',
        'cores': 2,
        'hasDocker': true,
        'containers': [
          {'id': 'a', 'name': 'api', 'image': 'api', 'status': 'Up', 'state': 'running'},
        ],
      })!;
      const out = '\n__slash__ UPTIME\nup 4 days\n__slash__ LOAD\n1.00 0.50 0.25 1/100 1\n'
          '__slash__ MEMORY\n              total used\nMem: 4000 1000 3000\n'
          '__slash__ DISK\nFilesystem 1024-blocks Used Available Capacity Mounted\n/dev/sda 100 40 60 40% /\n';
      final next = full.withNumbers(parseSnapshot(out));
      expect(next.hostname, 'web-1');
      expect(next.cores, 2);
      expect(next.containers.single.name, 'api');
      expect(next.uptime, '4 days');
      expect(next.cpuPercent, 50);
      expect(next.memPercent, 25);
      expect(next.diskPercent, 40);
    });

    test('ignores data it cannot read', () {
      expect(ServerSnapshot.tryFromJson(null), isNull);
      expect(ServerSnapshot.tryFromJson('x'), isNull);
      expect(ServerSnapshot.tryFromJson({'hostname': 'web-1'}), isNull);
    });
  });

  group('detectLogLevel', () {
    test('errors across formats', () {
      expect(detectLogLevel('2024-01-01 ERROR db connection refused'), LogLevel.error);
      expect(detectLogLevel('[FATAL] out of memory'), LogLevel.error);
      expect(detectLogLevel('time=1 level=error msg="boom"'), LogLevel.error);
      expect(detectLogLevel('{"level":"error","msg":"x"}'), LogLevel.error);
      expect(detectLogLevel('Traceback (most recent call last):'), LogLevel.error);
      expect(detectLogLevel('systemd[1]: nginx.service: Failed with result'), LogLevel.error);
    });

    test('warnings, info, debug, plain', () {
      expect(detectLogLevel('WARN disk almost full'), LogLevel.warn);
      expect(detectLogLevel('level=warning msg=slow'), LogLevel.warn);
      expect(detectLogLevel('INFO server started on :8080'), LogLevel.info);
      expect(detectLogLevel('{"level":"debug"}'), LogLevel.debug);
      expect(detectLogLevel('GET /health 200 3ms'), LogLevel.plain);
    });

    test('does not match level words inside other words', () {
      expect(detectLogLevel('information about the terrorist'), LogLevel.plain);
    });
  });

  group('LineAssembler', () {
    test('joins chunks and keeps partial lines', () {
      final a = LineAssembler();
      expect(a.push('hel'), isEmpty);
      expect(a.push('lo\nwor'), ['hello']);
      expect(a.push('ld\r\n\x1b[31mred\x1b[0m\n'), ['world', 'red']);
      expect(a.flush(), isNull);
      a.push('tail');
      expect(a.flush(), 'tail');
    });

    test('appendCapped drops oldest', () {
      final buf = [for (var i = 0; i < 5; i++) '$i'];
      expect(appendCapped(buf, ['5', '6'], cap: 5), 2);
      expect(buf, ['2', '3', '4', '5', '6']);
      expect(appendCapped(buf, const [], cap: 5), 0);
    });

    test('findMatches is case-insensitive', () {
      expect(findMatches('Error: error!', 'ERROR'), [(0, 5), (7, 12)]);
      expect(findMatches('abc', ''), isEmpty);
    });
  });

  group('extra keys', () {
    test('escape sequences', () {
      expect(extraKeySequence(ExtraKey.esc), '\x1b');
      expect(extraKeySequence(ExtraKey.tab), '\t');
      expect(extraKeySequence(ExtraKey.up), '\x1b[A');
      expect(extraKeySequence(ExtraKey.down), '\x1b[B');
      expect(extraKeySequence(ExtraKey.right), '\x1b[C');
      expect(extraKeySequence(ExtraKey.left), '\x1b[D');
      expect(extraKeySequence(ExtraKey.pipe), '|');
      expect(extraKeySequence(ExtraKey.tilde), '~');
      expect(extraKeySequence(ExtraKey.ctrl), isNull);
    });

    test('application cursor mode', () {
      expect(extraKeySequence(ExtraKey.up, appCursor: true), '\x1bOA');
      expect(extraKeySequence(ExtraKey.home, appCursor: true), '\x1bOH');
    });

    test('ctrl modifier', () {
      expect(applyCtrl('c'), '\x03');
      expect(applyCtrl('C'), '\x03');
      expect(applyCtrl('d'), '\x04');
      expect(applyCtrl('['), '\x1b');
      expect(applyCtrl(' '), '\x00');
      expect(applyCtrl('1'), '1');
      expect(applyCtrl('ab'), 'ab');
    });
  });

  group('runbooks', () {
    test('parseSteps drops blanks and comments', () {
      expect(parseSteps('  uptime \n\n# comment\n  df -h /\n   # indented comment'), ['uptime', 'df -h /']);
      expect(parseSteps(''), isEmpty);
      expect(parseSteps(stepsToText(['a', 'b'])), ['a', 'b']);
    });

    test('stop on error', () {
      expect(shouldStopAfter(ok: false, stopOnError: true), isTrue);
      expect(shouldStopAfter(ok: false, stopOnError: false), isFalse);
      expect(shouldStopAfter(ok: true, stopOnError: true), isFalse);
    });
  });

  group('server form validation', () {
    test('name', () {
      expect(ServerFormRules.name(''), isNotNull);
      expect(ServerFormRules.name('api-prod'), isNull);
      expect(ServerFormRules.name('x' * 41), isNotNull);
    });

    test('host', () {
      expect(ServerFormRules.host('203.0.113.10'), isNull);
      expect(ServerFormRules.host('host.example.com'), isNull);
      expect(ServerFormRules.host('::1'), isNull);
      expect(ServerFormRules.host(''), isNotNull);
      expect(ServerFormRules.host('ssh://host'), isNotNull);
      expect(ServerFormRules.host('root@host'), isNotNull);
      expect(ServerFormRules.host('my host'), isNotNull);
      expect(ServerFormRules.host('-bad'), isNotNull);
    });

    test('port and username', () {
      expect(ServerFormRules.port('22'), isNull);
      expect(ServerFormRules.port('0'), isNotNull);
      expect(ServerFormRules.port('70000'), isNotNull);
      expect(ServerFormRules.port('ab'), isNotNull);
      expect(ServerFormRules.username('deploy'), isNull);
      expect(ServerFormRules.username('de ploy'), isNotNull);
      expect(ServerFormRules.username(''), isNotNull);
    });

    test('secrets', () {
      const key = '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----';
      expect(ServerFormRules.privateKey(key, required: true), isNull);
      expect(ServerFormRules.privateKey('', required: true), isNotNull);
      expect(ServerFormRules.privateKey('', required: false), isNull);
      expect(ServerFormRules.privateKey('ssh-ed25519 AAAA', required: false), isNotNull);
      expect(ServerFormRules.password('', required: true), isNotNull);
      expect(ServerFormRules.password('', required: false), isNull);
    });

    test('parseTags', () {
      expect(parseTags('Prod, eu-west  docker,prod'), ['prod', 'eu-west', 'docker']);
      expect(parseTags('  '), isEmpty);
    });
  });
}
