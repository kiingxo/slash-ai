/// Network recon that runs from the phone. Everything here is passive or a
/// single connection to a host you name: lookups, one HTTP request, one TLS
/// handshake, a connect per port.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// One line of tool output. [tone] colours it in the console.
class KitLine {
  const KitLine(this.text, {this.tone = KitTone.plain, this.key});

  final String text;
  final KitTone tone;

  /// Left column label, e.g. `A`, `status`, `:443`.
  final String? key;

  @override
  String toString() => key == null ? text : '${key!.padRight(14)} $text';
}

enum KitTone { plain, dim, good, warn, bad, accent }

class KitResult {
  const KitResult(this.lines, {this.summary});

  final List<KitLine> lines;

  /// One-line verdict shown above the output.
  final String? summary;

  String get text => [?summary, ...lines.map((l) => '$l')].join('\n');
}

// ─────────────────────────────────────────────────────────────── DNS

const dnsTypes = ['A', 'AAAA', 'CNAME', 'MX', 'NS', 'TXT', 'CAA', 'SOA'];
const _typeCodes = {1: 'A', 2: 'NS', 5: 'CNAME', 6: 'SOA', 15: 'MX', 16: 'TXT', 28: 'AAAA', 257: 'CAA'};

/// Normalises "https://Shop.Example.com/path" to "shop.example.com".
String hostOf(String input) {
  var s = input.trim();
  if (s.contains('://')) s = Uri.tryParse(s)?.host ?? s;
  s = s.split('/').first;
  if (!s.startsWith('[') && s.split(':').length == 2) s = s.split(':').first;
  return s.toLowerCase().replaceAll(RegExp(r'\.$'), '');
}

/// Parses a DNS-over-HTTPS JSON answer into (type, value, ttl).
List<(String, String, int)> parseDohAnswer(Map<String, dynamic> j) => [
  for (final a in (j['Answer'] as List? ?? const []).whereType<Map<String, dynamic>>())
    (_typeCodes[a['type']] ?? '${a['type']}', '${a['data']}'.replaceAll('"', ''), (a['TTL'] as num?)?.toInt() ?? 0),
];

Future<KitResult> dnsLookup(String input, {http.Client? client, List<String> types = dnsTypes}) async {
  final host = hostOf(input);
  if (host.isEmpty) throw ArgumentError('Give a domain name');
  final c = client ?? http.Client();
  try {
    Future<List<(String, String, int)>> q(String name, String type) async {
      final r = await c
          .get(
            Uri.https('cloudflare-dns.com', '/dns-query', {'name': name, 'type': type}),
            headers: {'accept': 'application/dns-json'},
          )
          .timeout(const Duration(seconds: 8));
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      if (j['Status'] == 3) throw const _NxDomain();
      return parseDohAnswer(j).where((a) => a.$1 == type || (type != 'CNAME' && a.$1 == 'CNAME')).toList();
    }

    final results = await Future.wait([
      for (final t in types) q(host, t).catchError((Object e) => e is _NxDomain ? throw e : <(String, String, int)>[]),
    ]);
    final lines = <KitLine>[];
    final seen = <String>{};
    for (final rows in results) {
      for (final (t, v, ttl) in rows) {
        if (!seen.add('$t $v')) continue;
        lines.add(
          KitLine(
            '$v  · ttl $ttl',
            key: t,
            tone: t == 'CNAME' ? KitTone.accent : KitTone.plain,
          ),
        );
      }
    }
    // Mail hygiene, the thing people forget.
    final txt = results[types.indexOf('TXT')].map((r) => r.$2).toList();
    final hasMx = types.contains('MX') && results[types.indexOf('MX')].isNotEmpty;
    final spf = txt.where((t) => t.startsWith('v=spf1')).firstOrNull;
    final dmarc = (await q('_dmarc.$host', 'TXT').catchError((Object _) => <(String, String, int)>[]))
        .map((r) => r.$2)
        .where((t) => t.startsWith('v=DMARC1'))
        .firstOrNull;
    if (hasMx || spf != null || dmarc != null) {
      lines.add(const KitLine('', tone: KitTone.dim));
      lines.add(
        spf == null
            ? const KitLine('missing: anyone can send mail as this domain', key: 'SPF', tone: KitTone.warn)
            : KitLine(spf, key: 'SPF', tone: spf.contains('+all') ? KitTone.bad : KitTone.good),
      );
      final policy = dmarc == null ? null : RegExp(r'p=(\w+)').firstMatch(dmarc)?.group(1);
      lines.add(
        dmarc == null
            ? const KitLine('missing', key: 'DMARC', tone: KitTone.warn)
            : KitLine(dmarc, key: 'DMARC', tone: policy == 'none' ? KitTone.warn : KitTone.good),
      );
    }
    final a = lines.where((l) => l.key == 'A' || l.key == 'AAAA').length;
    return KitResult(
      lines,
      summary: lines.isEmpty
          ? '$host has no records'
          : '$host · $a address${a == 1 ? '' : 'es'} · ${seen.length} records',
    );
  } on _NxDomain {
    return KitResult(const [], summary: '$host does not exist (NXDOMAIN)');
  } finally {
    if (client == null) c.close();
  }
}

class _NxDomain implements Exception {
  const _NxDomain();
}

// ─────────────────────────────────────────────────────────── HTTP probe

/// Security headers worth having, with what each prevents.
const securityHeaders = {
  'strict-transport-security': 'forces HTTPS (HSTS)',
  'content-security-policy': 'limits script sources (XSS)',
  'x-content-type-options': 'stops MIME sniffing',
  'x-frame-options': 'stops clickjacking',
  'referrer-policy': 'limits referrer leaks',
  'permissions-policy': 'limits browser features',
};

/// A–F from which security headers are present (CSP frame-ancestors counts
/// for X-Frame-Options).
String headerGrade(Map<String, String> headers, {required bool https}) {
  final h = {for (final e in headers.entries) e.key.toLowerCase(): e.value};
  var have = 0;
  for (final k in securityHeaders.keys) {
    if (h.containsKey(k)) {
      have++;
    } else if (k == 'x-frame-options' && (h['content-security-policy'] ?? '').contains('frame-ancestors')) {
      have++;
    } else if (k == 'strict-transport-security' && !https) {
      have++; // not applicable
    }
  }
  return switch (have) {
    6 => 'A',
    5 => 'B',
    4 => 'C',
    3 => 'D',
    _ => 'F',
  };
}

Future<KitResult> httpProbe(String input, {http.Client? client, String method = 'GET'}) async {
  var url = Uri.parse(input.trim().contains('://') ? input.trim() : 'https://${input.trim()}');
  final c = client ?? http.Client();
  final lines = <KitLine>[];
  try {
    final sw = Stopwatch()..start();
    http.StreamedResponse? res;
    for (var hop = 0; hop < 8; hop++) {
      final req = http.Request(method, url)
        ..followRedirects = false
        ..headers['user-agent'] = 'slash-kit/2';
      final t0 = sw.elapsedMilliseconds;
      res = await c.send(req).timeout(const Duration(seconds: 15));
      final ttfb = sw.elapsedMilliseconds - t0;
      final loc = res.headers['location'];
      if (res.isRedirect || (res.statusCode >= 300 && res.statusCode < 400 && loc != null)) {
        lines.add(KitLine('${res.statusCode} → $loc  (${ttfb}ms)', key: 'redirect', tone: KitTone.dim));
        await res.stream.drain<void>();
        url = url.resolve(loc!);
        continue;
      }
      final body = await res.stream.toBytes();
      final total = sw.elapsedMilliseconds - t0;
      lines
        ..add(
          KitLine(
            '${res.statusCode} ${res.reasonPhrase ?? ''}',
            key: 'status',
            tone: res.statusCode < 400 ? KitTone.good : KitTone.bad,
          ),
        )
        ..add(KitLine(url.toString(), key: 'final url'))
        ..add(
          KitLine(
            'first byte ${ttfb}ms · total ${total}ms · ${body.length} bytes',
            key: 'timing',
            tone: ttfb > 800 ? KitTone.warn : KitTone.plain,
          ),
        );
      break;
    }
    final r = res!;
    for (final k in [
      'server',
      'x-powered-by',
      'via',
      'cf-ray',
      'x-cache',
      'cache-control',
      'content-type',
      'content-encoding',
      'alt-svc',
    ]) {
      final v = r.headers[k];
      if (v != null) lines.add(KitLine(v, key: k, tone: k == 'x-powered-by' ? KitTone.warn : KitTone.dim));
    }
    final grade = headerGrade(r.headers, https: url.scheme == 'https');
    lines.add(const KitLine('', tone: KitTone.dim));
    for (final e in securityHeaders.entries) {
      final present = r.headers.containsKey(e.key);
      lines.add(
        KitLine(
          present ? r.headers[e.key]! : 'missing — ${e.value}',
          key: e.key.replaceAll('content-', '').replaceAll('strict-transport-', 'hsts').replaceAll('-security', ''),
          tone: present ? KitTone.good : KitTone.warn,
        ),
      );
    }
    return KitResult(lines, summary: '${r.statusCode} · headers grade $grade');
  } finally {
    if (client == null) c.close();
  }
}

// ─────────────────────────────────────────────────────────────── RDAP

/// Registration data: who holds a domain, when it expires, its nameservers.
Future<KitResult> rdapLookup(String input, {http.Client? client}) async {
  final q = hostOf(input);
  final isIp = RegExp(r'^[\d.]+$|:').hasMatch(q);
  final c = client ?? http.Client();
  try {
    final r = await c
        .get(Uri.https('rdap.org', '/${isIp ? 'ip' : 'domain'}/$q'), headers: {'accept': 'application/rdap+json'})
        .timeout(const Duration(seconds: 15));
    if (r.statusCode == 404) return KitResult(const [], summary: '$q is not registered (or the registry has no RDAP)');
    if (r.statusCode >= 400) throw StateError('RDAP answered ${r.statusCode}');
    return parseRdap(q, jsonDecode(r.body) as Map<String, dynamic>, now: DateTime.now());
  } finally {
    if (client == null) c.close();
  }
}

KitResult parseRdap(String q, Map<String, dynamic> j, {required DateTime now}) {
  final lines = <KitLine>[];
  DateTime? expires;
  for (final e in (j['events'] as List? ?? const []).whereType<Map<String, dynamic>>()) {
    final at = DateTime.tryParse('${e['eventDate']}');
    if (at == null) continue;
    final action = '${e['eventAction']}';
    if (action == 'expiration') expires = at;
    if (const {'registration', 'expiration', 'last changed'}.contains(action)) {
      lines.add(KitLine(at.toIso8601String().substring(0, 10), key: action == 'last changed' ? 'changed' : action));
    }
  }
  String? registrar;
  for (final ent in (j['entities'] as List? ?? const []).whereType<Map<String, dynamic>>()) {
    final roles = (ent['roles'] as List? ?? const []).map((r) => '$r');
    if (!roles.contains('registrar') && !roles.contains('registrant')) continue;
    final vcard = ent['vcardArray'];
    String? fn;
    if (vcard is List && vcard.length > 1 && vcard[1] is List) {
      for (final f in vcard[1] as List) {
        if (f is List && f.isNotEmpty && f[0] == 'fn') fn = '${f.last}';
      }
    }
    if (roles.contains('registrar')) registrar = fn ?? registrar;
  }
  if (registrar != null) lines.insert(0, KitLine(registrar, key: 'registrar'));
  if (j['name'] != null && j['startAddress'] != null) {
    lines.insert(0, KitLine('${j['startAddress']} – ${j['endAddress']} (${j['name']})', key: 'network'));
    if (j['country'] != null) lines.add(KitLine('${j['country']}', key: 'country'));
  }
  for (final ns in (j['nameservers'] as List? ?? const []).whereType<Map<String, dynamic>>()) {
    lines.add(KitLine('${ns['ldhName']}'.toLowerCase(), key: 'ns', tone: KitTone.dim));
  }
  final status = (j['status'] as List? ?? const []).map((s) => '$s').toList();
  if (status.isNotEmpty) lines.add(KitLine(status.join(', '), key: 'status', tone: KitTone.dim));
  String? summary;
  if (expires != null) {
    final days = expires.difference(now).inDays;
    summary = days < 0 ? '$q EXPIRED ${-days} days ago' : '$q expires in $days days';
    lines.add(
      KitLine(
        '$days days left',
        key: 'renewal',
        tone: days < 0 ? KitTone.bad : (days < 30 ? KitTone.warn : KitTone.good),
      ),
    );
  }
  return KitResult(lines, summary: summary ?? q);
}

// ─────────────────────────────────────────────────────────── public IP

Future<KitResult> whereAmI({http.Client? client}) async {
  final c = client ?? http.Client();
  try {
    final r = await c.get(Uri.parse('https://1.1.1.1/cdn-cgi/trace')).timeout(const Duration(seconds: 8));
    final kv = {
      for (final l in const LineSplitter().convert(r.body))
        if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1),
    };
    return KitResult([
      KitLine(kv['ip'] ?? '?', key: 'public ip', tone: KitTone.accent),
      KitLine('${kv['loc'] ?? '?'} via Cloudflare ${kv['colo'] ?? ''}', key: 'location'),
      KitLine(kv['http'] ?? '?', key: 'http'),
      KitLine(kv['tls'] ?? '?', key: 'tls'),
      KitLine(kv['warp'] == 'on' ? 'on' : 'off', key: 'warp'),
    ], summary: 'This phone is ${kv['ip']}');
  } finally {
    if (client == null) c.close();
  }
}
