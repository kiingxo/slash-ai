import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:slash/kit/decode.dart';
import 'package:slash/kit/net.dart';
import 'package:slash/kit/remote.dart';

void main() {
  test('hostOf strips scheme, path and port', () {
    expect(hostOf('https://Shop.Example.com/cart?x=1'), 'shop.example.com');
    expect(hostOf('example.com:8443'), 'example.com');
    expect(hostOf('example.com.'), 'example.com');
  });

  test('dns lookup reads DoH answers and flags missing DMARC', () async {
    final client = MockClient((req) async {
      final name = req.url.queryParameters['name']!;
      final type = req.url.queryParameters['type']!;
      final answers = switch ((name, type)) {
        ('example.com', 'A') => [
          {'type': 1, 'data': '93.184.215.14', 'TTL': 300},
        ],
        ('example.com', 'MX') => [
          {'type': 15, 'data': '10 mail.example.com.', 'TTL': 300},
        ],
        ('example.com', 'TXT') => [
          {'type': 16, 'data': '"v=spf1 -all"', 'TTL': 300},
        ],
        _ => <Map<String, Object>>[],
      };
      return http.Response(jsonEncode({'Status': 0, 'Answer': answers}), 200);
    });
    final r = await dnsLookup('https://example.com/', client: client);
    expect(r.lines.firstWhere((l) => l.key == 'A').text, startsWith('93.184.215.14'));
    expect(r.lines.firstWhere((l) => l.key == 'SPF').tone, KitTone.good);
    expect(r.lines.firstWhere((l) => l.key == 'DMARC').tone, KitTone.warn);
    expect(r.summary, contains('1 address'));
  });

  test('NXDOMAIN is reported, not thrown', () async {
    final client = MockClient((_) async => http.Response(jsonEncode({'Status': 3}), 200));
    final r = await dnsLookup('nope.invalid', client: client);
    expect(r.summary, contains('does not exist'));
  });

  test('http probe follows redirects and grades headers', () async {
    final client = MockClient((req) async {
      if (req.url.path.isEmpty || req.url.path == '/') return http.Response('', 301, headers: {'location': '/home'});
      return http.Response(
        'hi',
        200,
        headers: {
          'strict-transport-security': 'max-age=63072000',
          'x-content-type-options': 'nosniff',
          'content-security-policy': "default-src 'self'; frame-ancestors 'none'",
          'x-powered-by': 'Express',
        },
      );
    });
    final r = await httpProbe('example.com', client: client);
    expect(r.lines.first.key, 'redirect');
    expect(r.lines.firstWhere((l) => l.key == 'final url').text, 'https://example.com/home');
    expect(r.summary, '200 · headers grade C');
    expect(r.lines.firstWhere((l) => l.key == 'x-powered-by').tone, KitTone.warn);
  });

  test('rdap: expiry countdown and registrar', () {
    final r = parseRdap('example.com', {
      'events': [
        {'eventAction': 'registration', 'eventDate': '1995-08-14T04:00:00Z'},
        {'eventAction': 'expiration', 'eventDate': '2026-12-25T04:00:00Z'},
      ],
      'entities': [
        {
          'roles': ['registrar'],
          'vcardArray': [
            'vcard',
            [
              ['version', {}, 'text', '4.0'],
              ['fn', {}, 'text', 'Example Registrar, Inc.'],
            ],
          ],
        },
      ],
      'nameservers': [
        {'ldhName': 'A.IANA-SERVERS.NET'},
      ],
    }, now: DateTime.utc(2026, 12, 10));
    expect(r.summary, 'example.com expires in 15 days');
    expect(r.lines.first.text, 'Example Registrar, Inc.');
    expect(r.lines.firstWhere((l) => l.key == 'renewal').tone, KitTone.warn);
    expect(r.lines.firstWhere((l) => l.key == 'ns').text, 'a.iana-servers.net');
  });

  test('jwt decode explains expiry and flags alg none', () {
    String enc(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
    final now = DateTime.utc(2026, 12, 10, 12);
    final exp = now.subtract(const Duration(hours: 3)).millisecondsSinceEpoch ~/ 1000;
    final r = decodeJwt('Bearer ${enc({'alg': 'none'})}.${enc({'sub': 'u_1', 'exp': exp})}.', now: now);
    expect(r.summary, contains('Expired 3h ago'));
    expect(r.lines.any((l) => l.key == 'warning'), isTrue);
    expect(r.lines.firstWhere((l) => l.key == 'sub').text, 'u_1');
  });

  test('cidr math', () {
    final r = cidr('10.1.2.3/22');
    expect(r.summary, '10.1.0.0/22 · 1022 hosts');
    expect(r.lines.firstWhere((l) => l.key == 'broadcast').text, '10.1.3.255');
    expect(r.lines.firstWhere((l) => l.key == 'scope').text, contains('private'));
    expect(() => cidr('300.1.1.1'), throwsArgumentError);
  });

  test('transforms decode base64 and hex, and hash', () {
    final r = transforms('aGVsbG8=');
    expect(r.lines.first.text, 'hello');
    expect(transforms('68656c6c6f').lines.first.text, 'hello');
    expect(
      transforms('abc').lines.firstWhere((l) => l.key == 'sha256').text,
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
  });

  test('time converts seconds and millis', () {
    expect(timeConvert('1700000000').summary, '2023-11-14T22:13:20.000Z');
    expect(timeConvert('1700000000000').summary, '2023-11-14T22:13:20.000Z');
  });

  test('generated uuid is v4', () {
    final uuid = generate().lines.firstWhere((l) => l.key == 'uuid v4').text;
    expect(uuid, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
  });

  test('remote curl timing becomes phases', () {
    final r = parseRemoteProbe(
      'http',
      'api-1',
      'example.com',
      'status 200\ndns 0.004\nconnect 0.020\ntls 0.061\nfirst_byte 0.912\ntotal 0.930\nremote 93.184.215.14:443\nhttp 2\nredirects 0\n',
    );
    expect(r.summary, 'api-1 → example.com · 200 in 930ms');
    final fb = r.lines.firstWhere((l) => l.key == 'first byte');
    expect(fb.text, '912ms  (+851)');
    expect(fb.tone, KitTone.warn);
    expect(remoteProbeScript('ping', "x'; rm -rf /"), startsWith("ping -c 5 -i 0.3 -W 2 'x'\\''; rm -rf /' "));
  });

  test('remote ping summary', () {
    final r = parseRemoteProbe(
      'ping',
      'api-1',
      '1.1.1.1',
      '5 packets transmitted, 5 received, 0% packet loss, time 1204ms\nrtt min/avg/max/mdev = 0.9/1.2/1.6/0.2 ms',
    );
    expect(r.summary, 'api-1 → 1.1.1.1 · avg 1.2ms, max 1.6ms, 0% loss');
  });

  test('trace counts silent hops and whether the target answered', () {
    const mtr = '''Start: 2026-12-10T22:34:44+0000
HOST: capture-1                 Loss%   Snt   Last   Avg  Best  Wrst StDev
  1.|-- ???                       100.0     5    0.0   0.0   0.0   0.0   0.0
  2.|-- ???                       100.0     5    0.0   0.0   0.0   0.0   0.0
  3.|-- one.one.one.one (1.1.1.1)  0.0%     5    4.8   4.9   4.8   5.0   0.1''';
    final r = parseRemoteProbe('trace', 'capture-1', '1.1.1.1', mtr);
    expect(r.summary, 'capture-1 → 1.1.1.1 · 3 hops, 2 silent · destination answered');
    final dead = parseRemoteProbe('trace', 'capture-1', '10.9.9.9', mtr.replaceAll(RegExp(r'one\.one.*'), '???'));
    expect(dead.summary, endsWith('destination did not answer'));
  });
}
