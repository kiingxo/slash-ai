import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:slash/core/storage/prefs.dart';
import 'package:slash/core/storage/vault.dart';
import 'package:slash/design/design.dart';
import 'package:slash/features/ops/alerts_page.dart';
import 'package:slash/ops/alerts/alerts_state.dart';
import 'package:slash/ops/alerts/alert_engine.dart';
import 'package:slash/ops/alerts/alert_models.dart';
import 'package:slash/ops/alerts/channel_payloads.dart';
import 'package:slash/ops/alerts/channel_sender.dart';
import 'package:slash/ops/alerts/http_check.dart';
import 'package:slash/ops/alerts/watchdog_script.dart';

Map<String, Object?> _json(String body) => (jsonDecode(body) as Map).cast<String, Object?>();

const _slack = AlertChannel(
  id: 'c1',
  type: ChannelType.slack,
  name: 'Slack ops',
  fields: {'url': 'https://hooks.slack.com/services/T0/B0/xyz'},
);
const _teams = AlertChannel(
  id: 'c2',
  type: ChannelType.teams,
  name: 'Teams',
  fields: {'url': 'https://prod-1.westus.logic.azure.com/workflows/abc/triggers/manual/paths/invoke?sig=s'},
);
const _discord = AlertChannel(
  id: 'c3',
  type: ChannelType.discord,
  name: 'Discord',
  fields: {'url': 'https://discord.com/api/webhooks/1/abc'},
);
const _telegram = AlertChannel(
  id: 'c4',
  type: ChannelType.telegram,
  name: 'Telegram',
  fields: {'token': '123456:ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'chat': '-100123'},
);
const _ntfy = AlertChannel(
  id: 'c5',
  type: ChannelType.ntfy,
  name: 'ntfy',
  fields: {'url': 'https://ntfy.sh/slash-alerts', 'token': 'tk_abc'},
);
const _pd = AlertChannel(
  id: 'c6',
  type: ChannelType.pagerduty,
  name: 'PagerDuty',
  minSeverity: Severity.critical,
  fields: {'key': 'abcdefghijklmnopqrstuvwxyz012345'},
);
const _hook = AlertChannel(
  id: 'c7',
  type: ChannelType.webhook,
  name: 'Hook',
  fields: {'url': 'https://example.com/hook', 'headers': 'X-Team: ops\nAuthorization: Bearer t', 'secret': "s3cr'et"},
);

AlertMessage _msg({MessageState state = MessageState.firing, Severity severity = Severity.critical}) => AlertMessage(
  state: state,
  severity: severity,
  title: AlertMessage.titleFor(state, severity, 'web-1', 'Disk / > 85%'),
  text: 'Disk / at 91% <root> & "quoted"',
  server: 'web-1',
  rule: 'Disk / > 85%',
  value: '91%',
  at: '2026-12-10T10:00:00.000Z',
  dedupKey: 'srv1:r1',
);

void main() {
  final t0 = DateTime.utc(2026, 12, 10, 10);
  DateTime at(int minutes) => t0.add(Duration(minutes: minutes));
  CheckSample v(double value) => CheckSample(value: value);
  const bad = CheckSample(status: SampleStatus.bad, detail: 'down');
  const ok = CheckSample(status: SampleStatus.ok);

  group('AlertEngine', () {
    test('fires only after the breach holds for forMinutes', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.cpu, threshold: 90, forMinutes: 5);
      expect(e.evaluate(rule, 's', v(95), at(0)), isEmpty);
      expect(e.evaluate(rule, 's', v(96), at(3)), isEmpty);
      final fired = e.evaluate(rule, 's', v(97), at(5));
      expect(fired.single.type, TransitionType.fired);
      expect(fired.single.notify, isTrue);
      expect(fired.single.key, 's:r');
      expect(e.evaluate(rule, 's', v(97), at(6)), isEmpty);
    });

    test('a dip below the threshold restarts the duration', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.cpu, threshold: 90, forMinutes: 5);
      e.evaluate(rule, 's', v(95), at(0));
      e.evaluate(rule, 's', v(50), at(3));
      expect(e.evaluate(rule, 's', v(95), at(5)), isEmpty);
      expect(e.evaluate(rule, 's', v(95), at(10)).single.type, TransitionType.fired);
    });

    test('hysteresis and recoverAfter prevent flapping', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.disk, threshold: 85, hysteresis: 5, recoverAfter: 2);
      expect(e.evaluate(rule, 's', v(86), at(0)).single.type, TransitionType.fired);
      // 83 is under the threshold but inside the band: still bad.
      expect(e.evaluate(rule, 's', v(83), at(1)), isEmpty);
      expect(e.evaluate(rule, 's', v(79), at(2)), isEmpty);
      final resolved = e.evaluate(rule, 's', v(78), at(3));
      expect(resolved.single.type, TransitionType.resolved);
      expect(resolved.single.notify, isTrue);
      expect(resolved.single.firedAt, at(0));
    });

    test('consecutive failures and no-data samples', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.unreachable, consecutive: 3);
      expect(e.evaluate(rule, 's', bad, at(0)), isEmpty);
      expect(e.evaluate(rule, 's', const CheckSample.noData(), at(1)), isEmpty);
      expect(e.evaluate(rule, 's', bad, at(2)), isEmpty);
      expect(e.evaluate(rule, 's', bad, at(3)).single.type, TransitionType.fired);
    });

    test('cooldown suppresses a re-fire, and its resolve stays silent', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.service, cooldownMinutes: 10);
      expect(e.evaluate(rule, 's', bad, at(0)).single.notify, isTrue);
      expect(e.evaluate(rule, 's', ok, at(1)).single.notify, isTrue);
      final refire = e.evaluate(rule, 's', bad, at(2)).single;
      expect(refire.type, TransitionType.fired);
      expect(refire.notify, isFalse);
      expect(e.evaluate(rule, 's', ok, at(3)).single.notify, isFalse);
    });

    test('late announce after cooldown, reminders, acknowledgement', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.service, cooldownMinutes: 10, renotifyMinutes: 30);
      e
        ..evaluate(rule, 's', bad, at(0))
        ..evaluate(rule, 's', ok, at(1));
      expect(e.evaluate(rule, 's', bad, at(2)).single.notify, isFalse);
      final late = e.evaluate(rule, 's', bad, at(10)).single;
      expect(late.type, TransitionType.reminder);
      expect(late.notify, isTrue);
      expect(e.evaluate(rule, 's', bad, at(20)), isEmpty);
      expect(e.evaluate(rule, 's', bad, at(40)).single.type, TransitionType.reminder);
      expect(e.evaluate(rule, 's', bad, at(80), acknowledged: true), isEmpty);
    });

    test('mute and maintenance silence notifications but still track', () {
      final e = AlertEngine();
      final rule = AlertRule(id: 'r', kind: AlertKind.memory, threshold: 90, mutedUntil: at(30));
      final fired = e.evaluate(rule, 's', v(95), at(0)).single;
      expect(fired.notify, isFalse);
      expect(e.isFiring('s:r'), isTrue);
      // Mute over and still firing: announced once.
      expect(e.evaluate(rule, 's', v(95), at(31)).single.notify, isTrue);
      const plain = AlertRule(id: 'p', kind: AlertKind.memory, threshold: 90);
      expect(e.evaluate(plain, 's', v(95), at(0), suppressed: true).single.notify, isFalse);
    });

    test('restore does not re-announce an open incident', () {
      final e = AlertEngine();
      const rule = AlertRule(id: 'r', kind: AlertKind.service);
      e.restore(
        Incident(
          id: 'i',
          ruleId: 'r',
          serverId: 's',
          severity: Severity.warning,
          title: 't',
          firedAt: at(0),
          notified: true,
        ),
      );
      expect(e.evaluate(rule, 's', bad, at(1)), isEmpty);
      expect(e.evaluate(rule, 's', ok, at(2)).single.type, TransitionType.resolved);
    });

    test('tls compares days left', () {
      const rule = AlertRule(id: 'r', kind: AlertKind.tls, threshold: 14);
      expect(AlertEngine.judge(rule, v(30)), SampleStatus.ok);
      expect(AlertEngine.judge(rule, v(7)), SampleStatus.bad);
      expect(AlertEngine.judge(rule, const CheckSample(status: SampleStatus.bad)), SampleStatus.bad);
    });
  });

  group('payloads', () {
    test('Slack Block Kit', () {
      final r = buildChannelRequest(_slack, _msg());
      expect(r.url.host, 'hooks.slack.com');
      final j = _json(r.body);
      expect(j['text'], '[CRITICAL] web-1: Disk / > 85%');
      final blocks = (j['blocks'] as List).cast<Map<String, Object?>>();
      expect(blocks.map((b) => b['type']), ['header', 'section', 'context']);
    });

    test('Teams Workflows adaptive card', () {
      final j = _json(buildChannelRequest(_teams, _msg()).body);
      expect(j['type'], 'message');
      final att = ((j['attachments'] as List).single as Map).cast<String, Object?>();
      expect(att['contentType'], 'application/vnd.microsoft.card.adaptive');
      expect(att.containsKey('contentUrl'), isTrue);
      expect(att['contentUrl'], isNull);
      final card = (att['content'] as Map).cast<String, Object?>();
      expect(card['type'], 'AdaptiveCard');
      expect(card['version'], '1.2');
      expect(card.containsKey('actions'), isFalse);
      final title = ((card['body'] as List).first as Map).cast<String, Object?>();
      expect(title['color'], 'Attention');
    });

    test('Discord embed colours by state', () {
      final firing = _json(buildChannelRequest(_discord, _msg()).body);
      final embed = ((firing['embeds'] as List).single as Map).cast<String, Object?>();
      expect(embed['color'], 0xF0506E);
      expect(embed['timestamp'], '2026-12-10T10:00:00.000Z');
      final resolved = _json(buildChannelRequest(_discord, _msg(state: MessageState.resolved)).body);
      expect(((resolved['embeds'] as List).single as Map)['color'], 0x6FCF8A);
    });

    test('Telegram HTML is escaped', () {
      final r = buildChannelRequest(_telegram, _msg());
      expect(r.url.toString(), 'https://api.telegram.org/bot123456:ABCDEFGHIJKLMNOPQRSTUVWXYZ/sendMessage');
      final j = _json(r.body);
      expect(j['parse_mode'], 'HTML');
      expect(j['chat_id'], '-100123');
      expect(j['text'], contains('&lt;root&gt; &amp;'));
      expect(j['text'], startsWith('<b>[CRITICAL]'));
    });

    test('ntfy headers', () {
      final r = buildChannelRequest(_ntfy, _msg());
      expect(r.headers['Priority'], '5');
      expect(r.headers['Tags'], 'slash,critical');
      expect(r.headers['Authorization'], 'Bearer tk_abc');
      expect(r.headers['Title'], '[CRITICAL] web-1: Disk / > 85%');
      expect(r.body, startsWith('Disk / at 91%'));
      expect(headerSafe('a·b\nc'), 'abc');
    });

    test('PagerDuty trigger and resolve share the dedup key', () {
      final trigger = _json(buildChannelRequest(_pd, _msg()).body);
      expect(trigger['event_action'], 'trigger');
      expect(trigger['dedup_key'], 'srv1:r1');
      expect((trigger['payload'] as Map)['severity'], 'critical');
      final resolve = _json(buildChannelRequest(_pd, _msg(state: MessageState.resolved)).body);
      expect(resolve['event_action'], 'resolve');
      expect(resolve['dedup_key'], 'srv1:r1');
      expect(resolve.containsKey('payload'), isFalse);
      expect(buildTestRequests(_pd, t0).length, 2);
    });

    test('generic webhook signs the exact body', () {
      final r = buildChannelRequest(_hook, _msg());
      expect(r.headers['X-Team'], 'ops');
      expect(r.headers['Authorization'], 'Bearer t');
      expect(r.headers['X-Slash-Event'], 'alert.firing');
      expect(r.headers['X-Slash-Signature'], signBody("s3cr'et", r.body));
      expect(r.headers['X-Slash-Signature'], startsWith('sha256='));
      // RFC 4231 test case 2.
      expect(
        signBody('Jefe', 'what do ya want for nothing?'),
        'sha256=5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843',
      );
      expect(_json(r.body)['dedup_key'], 'srv1:r1');
    });

    test('grouping: one message per host, PagerDuty per rule', () {
      final a = _msg();
      final b = AlertMessage(
        state: MessageState.firing,
        severity: Severity.warning,
        title: 'x',
        text: 'Memory at 95%',
        server: 'web-1',
        rule: 'Memory > 90%',
        value: '95%',
        at: a.at,
        dedupKey: 'srv1:r2',
      );
      final plan = planDeliveries([_slack, _pd], [a, b]);
      final slack = plan.where((p) => p.$1.id == 'c1').toList();
      expect(slack.single.$2.title, '[CRITICAL] web-1: 2 alerts firing');
      expect(slack.single.$2.text, contains('- Memory > 90%: Memory at 95%'));
      // PagerDuty is critical-only: only the disk alert.
      expect(plan.where((p) => p.$1.id == 'c6').map((p) => p.$2.dedupKey), ['srv1:r1']);
    });
  });

  group('validation and checks', () {
    test('channel fields', () {
      final url = ChannelType.slack.fields.single;
      expect(url.validate(ChannelType.slack, ''), 'Required');
      expect(url.validate(ChannelType.slack, 'https://example.com/x'), isNotNull);
      expect(url.validate(ChannelType.slack, 'https://hooks.slack.com/services/a'), isNull);
      final chat = ChannelType.telegram.fields.last;
      expect(chat.validate(ChannelType.telegram, '@my_channel'), isNull);
      expect(chat.validate(ChannelType.telegram, 'my channel'), isNotNull);
      expect(_pd.configured, isTrue);
      expect(const AlertChannel(id: 'x', type: ChannelType.pagerduty, name: 'p').configured, isFalse);
    });

    test('http verdict', () {
      const rule = AlertRule(
        id: 'h',
        kind: AlertKind.http,
        target: 'https://api.example.com/health',
        bodyContains: 'ok',
        maxLatencyMs: 500,
      );
      expect(httpVerdict(rule, status: 200, latencyMs: 120, body: '{"status":"ok"}').status, SampleStatus.ok);
      expect(httpVerdict(rule, status: 503, latencyMs: 120).status, SampleStatus.bad);
      expect(httpVerdict(rule, status: 200, latencyMs: 900, body: 'ok').detail, contains('slow'));
      expect(httpVerdict(rule, status: 200, latencyMs: 10, body: 'nope').detail, contains('missing'));
      expect(httpVerdict(rule, latencyMs: 10, error: 'refused').detail, contains('unreachable'));
      expect(
        httpVerdict(rule.copyWith(expectStatus: 401), status: 401, latencyMs: 5, body: 'ok').status,
        SampleStatus.ok,
      );
    });

    test('probe output parsing', () {
      final res = parseProbeOutput(
        'junk\n__slash__ R:a\n|91.5|Disk / at 91.5%\n__slash__ R:b\nbad|0|Service nginx is failed\n'
        '__slash__ R:c\nnodata||docker: permission denied\n__slash__ WATCHDOG\n1765360000\n1765360300\n',
      );
      expect(res.samples['a']!.value, 91.5);
      expect(res.samples['a']!.status, isNull);
      expect(res.samples['b']!.status, SampleStatus.bad);
      expect(res.samples['b']!.detail, 'Service nginx is failed');
      expect(res.samples['c']!.status, SampleStatus.noData);
      expect(res.watchdogAge, const Duration(minutes: 5));
    });

    test('rule round trip and presets', () {
      final r = AlertRule(
        id: 'x',
        kind: AlertKind.http,
        target: 'https://a.b/c',
        serverId: 's',
        mutedUntil: t0,
        expectStatus: 204,
      );
      final back = AlertRule.fromJson(r.toJson())!;
      expect(back.toJson(), r.toJson());
      expect(RulePreset.all.map((p) => p.rule.describe), contains('CPU > 90% for 5m'));
      final i = Incident(id: 'i', ruleId: 'r', serverId: 's', severity: Severity.critical, title: 't', firedAt: t0);
      expect(Incident.fromJson(i.toJson())!.toJson(), i.toJson());
      expect(i.dedupKey, 's:r');
    });
  });

  group('watchdog generator', () {
    final evilName = r"""Load > 5 '$(touch pwned)' `id` "x" \n""";
    final spec = WatchdogSpec(
      serverId: 'srv1',
      serverName: "web-1's box",
      rules: [
        const AlertRule(id: 'mem', kind: AlertKind.memory, threshold: 90),
        AlertRule(id: 'load', kind: AlertKind.load, threshold: 5, severity: Severity.critical, name: evilName),
        const AlertRule(id: 'other', kind: AlertKind.cpu, threshold: 90, serverId: 'srv2'),
        const AlertRule(id: 'phone', kind: AlertKind.http, target: 'https://x.y'),
        const AlertRule(id: 'down', kind: AlertKind.unreachable),
        const AlertRule(id: 'off', kind: AlertKind.disk, threshold: 1, enabled: false),
      ],
      channels: [_slack, _pd, _hook, _ntfy, _telegram],
      heartbeatUrl: 'https://hc-ping.com/uuid',
    );

    test('selects server-side rules only', () {
      expect(spec.effectiveRules.map((r) => r.id), ['mem', 'load']);
      final script = buildWatchdogScript(spec, generatedAt: t0);
      expect(script, startsWith('#!/bin/sh\n'));
      expect(script, contains('R_ID=mem R_KIND=memory'));
      expect(script, isNot(contains('R_ID=other')));
      expect(script, isNot(contains('hooks.slack.com')), reason: 'secrets belong in the config');
      expect(script, contains("WD_SERVER='web-1'\\''s box'"));
      expect(buildWatchdogScript(spec, generatedAt: t0), script);
      expect(spec.fingerprint, hasLength(12));
      expect(
        WatchdogSpec(
          serverId: 'srv1',
          serverName: "web-1's box",
          rules: spec.rules,
          channels: const [_slack],
        ).fingerprint,
        isNot(spec.fingerprint),
      );
      expect(
        () => buildWatchdogScript(
          WatchdogSpec(
            serverId: 's',
            serverName: 's',
            rules: const [AlertRule(id: 'bad id;rm', kind: AlertKind.cpu)],
            channels: const [],
          ),
        ),
        throwsArgumentError,
      );
    });

    test('config carries templates for every state and severity', () {
      final conf = buildWatchdogConfig(spec);
      expect(conf, contains('CH_COUNT=5'));
      expect(conf, contains('CH_1_B_firing_critical='));
      expect(conf, contains('CH_2_TYPE=pagerduty'));
      expect(conf, contains('CH_3_HMAC='));
      expect(conf, contains('@@TITLE@@'));
    });

    test('commands quote ids and timestamps', () {
      expect(ackCommand('r1'), contains('state/r1.ack'));
      expect(muteCommand('r1', DateTime.fromMillisecondsSinceEpoch(1765360000000)), contains('1765360000'));
      expect(() => ackCommand('../x'), throwsArgumentError);
      final up = configUploadScript("A='b'\n", 'SLASH_EOF_x');
      expect(up, contains("<<'SLASH_EOF_x'"));
      expect(up, contains(base64.encode(utf8.encode("A='b'\n"))));
    });

    test('status parsing', () {
      final s = parseWatchdogStatus(
        'installed=yes\nversion=1\nfingerprint=abc\nscheduler=systemd\nlast_run=1765360000\nnow=1765360400\n'
        'firing=1\nchannels=2\nheartbeat=yes\n\n== rules\nfiring\tmem\twarning\tMemory > 90%\tMemory at 95%\n'
        '== events\n1765360000\tfired\tmem\twarning\tMemory > 90%\tMemory at 95%\n== log\nline\n',
      );
      expect(s.installed, isTrue);
      expect(s.scheduler, 'systemd');
      expect(s.stale, isTrue);
      expect(s.rules.single.firing, isTrue);
      expect(s.events.single.fired, isTrue);
      expect(s.log, ['line']);
      expect(parseWatchdogStatus('installed=no\n').installed, isFalse);
    });

    final hasSh = !Platform.isWindows && File('/bin/sh').existsSync();

    test('generated scripts parse with sh -n', () async {
      final dir = await Directory.systemTemp.createTemp('slash-wd-syntax');
      addTearDown(() => dir.delete(recursive: true));
      final files = {
        'watchdog.sh': buildWatchdogScript(spec),
        'watchdog.conf': buildWatchdogConfig(spec),
        'probe.sh': buildProbeScript(spec.effectiveRules),
        'install.sh': installCommand('echo hi'),
        'uninstall.sh': uninstallCommand,
      };
      final shells = ['sh', if (await _has('dash')) 'dash', if (await _has('bash')) 'bash'];
      for (final e in files.entries) {
        final f = File('${dir.path}/${e.key}')..writeAsStringSync(e.value);
        for (final shell in shells) {
          final r = await Process.run(shell, ['-n', f.path]);
          expect(r.exitCode, 0, reason: '$shell ${e.key}: ${r.stderr}');
        }
      }
    }, skip: !hasSh);

    test('smoke: fires, groups, resolves and signs with a fake /proc', () async {
      final dir = await Directory.systemTemp.createTemp('slash-wd');
      addTearDown(() => dir.delete(recursive: true));
      final proc = Directory('${dir.path}/proc')..createSync();
      final outbox = Directory('${dir.path}/outbox')..createSync();
      final wd = Directory('${dir.path}/wd')..createSync();
      File('${wd.path}/watchdog.sh').writeAsStringSync(buildWatchdogScript(spec));
      File('${wd.path}/watchdog.conf').writeAsStringSync(buildWatchdogConfig(spec));

      void metrics({required int memAvailKb, required String load}) {
        File(
          '${proc.path}/meminfo',
        ).writeAsStringSync('MemTotal:       1000000 kB\nMemFree:          10000 kB\nMemAvailable:   $memAvailKb kB\n');
        File('${proc.path}/loadavg').writeAsStringSync('$load 1.00 1.00 1/100 1234\n');
      }

      Future<ProcessResult> run([List<String> args = const []]) => Process.run(
        'sh',
        ['${wd.path}/watchdog.sh', ...args],
        workingDirectory: dir.path,
        environment: {'SLASH_WD_PROC': proc.path, 'SLASH_WD_OUTBOX': outbox.path},
      );

      List<({String url, Map<String, String> headers, String body})> drain() {
        final files = outbox.listSync().whereType<File>().where((f) => f.path.endsWith('.req')).toList()
          ..sort(
            (a, b) =>
                int.parse(a.uri.pathSegments.last.split('.').first)
                    .compareTo(int.parse(b.uri.pathSegments.last.split('.').first)),
          );
        final out = [
          for (final f in files)
            () {
              final text = f.readAsStringSync();
              final split = text.indexOf('\n\n');
              final head = text.substring(0, split).split('\n');
              return (
                url: head.first,
                headers: parseHeaderLines(head.skip(1).join('\n')),
                body: text.substring(split + 2),
              );
            }(),
        ];
        for (final f in files) {
          f.deleteSync();
        }
        return out;
      }

      // Run 1: memory 95%, load 9 -> both fire.
      metrics(memAvailKb: 50000, load: '9.00');
      var r = await run();
      expect(r.exitCode, 0, reason: '${r.stderr}');
      var sent = drain();
      expect(File('${dir.path}/pwned').existsSync(), isFalse);
      expect(File('${outbox.path}/heartbeat').readAsStringSync().trim(), 'https://hc-ping.com/uuid');

      final slack = sent.where((s) => s.url.contains('hooks.slack.com')).toList();
      expect(slack, hasLength(1), reason: 'grouped per host');
      final sj = _json(slack.single.body);
      expect(sj['text'], "[CRITICAL] web-1's box: 2 alerts firing");
      final section = (((sj['blocks'] as List)[1] as Map)['text'] as Map)['text'] as String;
      expect(section, contains('Memory at 95.0%'));
      expect(section, contains(r"""'$(touch pwned)' `id` "x" \n"""));

      final pd = sent.where((s) => s.url.contains('pagerduty')).toList();
      expect(pd, hasLength(1), reason: 'PagerDuty is critical-only');
      final pj = _json(pd.single.body);
      expect(pj['event_action'], 'trigger');
      expect(pj['dedup_key'], 'srv1:load');
      expect((pj['payload'] as Map)['custom_details'], containsPair('value', '9.00'));

      final hook = sent.singleWhere((s) => s.url == 'https://example.com/hook');
      expect(_json(hook.body)['event'], 'alert.firing');
      expect(hook.headers['X-Team'], 'ops');
      if (await _has('openssl')) {
        expect(hook.headers['X-Slash-Signature'], signBody("s3cr'et", hook.body));
      }

      final ntfy = sent.singleWhere((s) => s.url.contains('ntfy.sh'));
      expect(ntfy.headers['Priority'], '5');
      expect(ntfy.headers['Title'], "[CRITICAL] web-1's box: 2 alerts firing");

      final tg = _json(sent.singleWhere((s) => s.url.contains('telegram')).body);
      expect(tg['text'], contains('"x"'));
      expect(tg['text'], startsWith('<b>[CRITICAL]'));

      // Run 2: still bad, nothing new (no renotify configured).
      r = await run();
      expect(drain(), isEmpty);

      // Status reflects firing rules.
      r = await run(['--status']);
      final status = parseWatchdogStatus('${r.stdout}');
      expect(status.installed, isTrue);
      expect(status.firing, 2);
      expect(status.rules.where((x) => x.firing).map((x) => x.ruleId), containsAll(['mem', 'load']));
      expect(status.events.where((e) => e.fired), hasLength(2));
      expect(status.lastRun, isNotNull);

      // Run 3: memory inside the hysteresis band (88%) stays firing; load clears.
      metrics(memAvailKb: 120000, load: '0.50');
      await run();
      sent = drain();
      final resolvedSlack = _json(sent.singleWhere((s) => s.url.contains('hooks.slack.com')).body);
      expect(resolvedSlack['text'], startsWith('[RESOLVED]'));
      expect(resolvedSlack['text'], contains('Load'));
      expect(_json(sent.singleWhere((s) => s.url.contains('pagerduty')).body)['event_action'], 'resolve');

      // Run 4: memory clears too.
      metrics(memAvailKb: 500000, load: '0.50');
      await run();
      sent = drain();
      expect(_json(sent.singleWhere((s) => s.url.contains('hooks.slack.com')).body)['text'], contains('Memory'));
      expect(sent.where((s) => s.url.contains('pagerduty')), isEmpty, reason: 'memory is warning');

      // --test reaches every channel.
      r = await run(['--test']);
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      sent = drain();
      expect(sent.where((s) => s.url.contains('pagerduty')).map((s) => _json(s.body)['event_action']), [
        'trigger',
        'resolve',
      ]);
      expect(sent.length, 6);
    }, skip: !hasSh);

    test('probe script runs and parses', () async {
      final dir = await Directory.systemTemp.createTemp('slash-probe');
      addTearDown(() => dir.delete(recursive: true));
      File('${dir.path}/meminfo').writeAsStringSync('MemTotal: 1000 kB\nMemAvailable: 250 kB\n');
      File('${dir.path}/loadavg').writeAsStringSync('2.50 1 1 1/1 1\n');
      final script = buildProbeScript(const [
        AlertRule(id: 'm', kind: AlertKind.memory, threshold: 90),
        AlertRule(id: 'l', kind: AlertKind.load, threshold: 4),
        AlertRule(id: 'd', kind: AlertKind.disk, target: '/', threshold: 99),
      ]);
      final r = await Process.run('sh', ['-c', script], environment: {'SLASH_WD_PROC': dir.path});
      final res = parseProbeOutput('${r.stdout}');
      expect(res.samples['m']!.value, 75);
      expect(res.samples['l']!.value, 2.5);
      expect(res.samples['d']!.value, isNotNull);
    }, skip: !hasSh);
  });

  testWidgets('Alerts screen and sheets render at phone width', (tester) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 844 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final now = DateTime.now();
    SharedPreferences.setMockInitialValues({
      'ops.servers': jsonEncode([
        {'id': 's1', 'name': 'production-web-server-with-a-long-name', 'host': 'web.example.com', 'username': 'deploy'},
      ]),
      AlertKeys.settings: jsonEncode({
        'phoneMonitoring': false,
        'watchdogs': {
          's1': {'fingerprint': 'abc', 'installedAt': now.toIso8601String(), 'scheduler': 'systemd'},
        },
      }),
      AlertKeys.rules: jsonEncode([
        for (final p in RulePreset.all) p.rule.copyWith(id: p.label.hashCode.toString(), serverId: 's1').toJson(),
        AlertRule(
          id: 'm',
          kind: AlertKind.memory,
          threshold: 90,
          mutedUntil: now.add(const Duration(hours: 2)),
        ).toJson(),
      ]),
      AlertKeys.channels: jsonEncode([
        for (final c in [_slack, _teams, _pd]) c.toJson(),
      ]),
      AlertKeys.incidents: jsonEncode([
        Incident(
          id: 'i1',
          ruleId: 'r',
          serverId: 's1',
          serverName: 'production-web-server-with-a-long-name',
          severity: Severity.critical,
          title: 'Container api-gateway-service-worker down',
          value: '0',
          firedAt: now.subtract(const Duration(minutes: 12)),
        ).toJson(),
        Incident(
          id: 'i2',
          ruleId: 'r2',
          serverId: 's1',
          serverName: 'web',
          severity: Severity.warning,
          title: 'Disk / > 85%',
          firedAt: now.subtract(const Duration(hours: 3)),
          resolvedAt: now.subtract(const Duration(hours: 2)),
        ).toJson(),
      ]),
    });
    final prefs = await Prefs.open();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [prefsProvider.overrideWithValue(prefs), vaultProvider.overrideWithValue(MemoryVault())],
        child: MaterialApp(theme: SlashTheme.dark(), home: const AlertsPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Container api-gateway-service-worker down'), findsOneWidget);
    expect(find.text('Ack'), findsOneWidget);

    await tester.tap(find.text('RULES'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('add →').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('New rule'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Endpoint down'),
      120,
      scrollable: find
          .descendant(
            of: find.byWidgetPredicate((w) => w is ListView && w.scrollDirection == Axis.horizontal),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.ensureVisible(find.text('Endpoint down'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Endpoint down'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Max latency ms'), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('CHANNELS'));
    await tester.pumpAndSettle();
    expect(find.text('Slack ops'), findsOneWidget);
    await tester.tap(find.text('add →').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Telegram'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Bot token'), findsOneWidget);
    await tester.tap(find.text('Send test'));
    await tester.pumpAndSettle();
    expect(find.text('Required'), findsWidgets);
  });
}

Future<bool> _has(String cmd) async {
  try {
    return (await Process.run('sh', ['-c', 'command -v $cmd'])).exitCode == 0;
  } catch (_) {
    return false;
  }
}
