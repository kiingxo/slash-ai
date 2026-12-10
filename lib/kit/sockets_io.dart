import 'dart:async';
import 'dart:io';

import 'net.dart';

/// Handshake and certificate of host[:port] (default 443).
Future<KitResult> tlsInspect(String input) async {
  final raw = input.trim();
  final host = hostOf(raw);
  final m = RegExp(r':(\d+)$')
      .firstMatch(raw.contains('://') ? (Uri.tryParse(raw)?.authority ?? raw) : raw.split('/').first);
  final port = int.tryParse(m?.group(1) ?? '') ?? 443;
  X509Certificate? cert;
  String? trustError;
  final sw = Stopwatch()..start();
  SecureSocket socket;
  try {
    socket = await SecureSocket.connect(
      host,
      port,
      timeout: const Duration(seconds: 10),
      supportedProtocols: ['h2', 'http/1.1'],
    );
  } on HandshakeException catch (e) {
    trustError = e.message;
    socket = await SecureSocket.connect(
      host,
      port,
      timeout: const Duration(seconds: 10),
      onBadCertificate: (c) {
        cert = c;
        return true;
      },
    );
  }
  final ms = sw.elapsedMilliseconds;
  cert ??= socket.peerCertificate;
  final alpn = socket.selectedProtocol;
  final address = socket.remoteAddress.address;
  socket.destroy();
  final c = cert;
  if (c == null) return KitResult(const [], summary: 'No certificate from $host:$port');
  final days = c.endValidity.difference(DateTime.now()).inDays;
  String cn(String dn) => RegExp(r'CN=([^,/]+)').firstMatch(dn)?.group(1) ?? dn;
  final lines = [
    KitLine(
      trustError == null ? 'trusted, hostname matches' : 'NOT trusted: $trustError',
      key: 'verdict',
      tone: trustError == null ? KitTone.good : KitTone.bad,
    ),
    KitLine(cn(c.subject), key: 'subject'),
    KitLine(cn(c.issuer), key: 'issuer'),
    KitLine(
      '${c.startValidity.toIso8601String().substring(0, 10)} → ${c.endValidity.toIso8601String().substring(0, 10)}',
      key: 'valid',
    ),
    KitLine(
      days < 0 ? 'expired ${-days} days ago' : '$days days left',
      key: 'expiry',
      tone: days < 0 ? KitTone.bad : (days < 14 ? KitTone.warn : KitTone.good),
    ),
    if (alpn != null) KitLine(alpn, key: 'alpn'),
    KitLine('$address:$port · handshake ${ms}ms', key: 'endpoint', tone: KitTone.dim),
    KitLine(_sha256Hint(c), key: 'sha1', tone: KitTone.dim),
  ];
  return KitResult(
    lines,
    summary: trustError != null ? 'Untrusted certificate on $host' : '$host · ${cn(c.issuer)} · $days days left',
  );
}

String _sha256Hint(X509Certificate c) => c.sha1.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':').toUpperCase();

/// Connects to each port once, in parallel, and reports open, closed or filtered.
Future<KitResult> portCheck(String input, List<int> ports) async {
  final host = hostOf(input);
  final targets = ports.toSet().take(32).toList()..sort();
  final results = await Future.wait([
    for (final p in targets)
      () async {
        final sw = Stopwatch()..start();
        try {
          final s = await Socket.connect(host, p, timeout: const Duration(seconds: 4));
          s.destroy();
          return (p, 'open', sw.elapsedMilliseconds);
        } on SocketException catch (e) {
          final refused =
              e.osError?.errorCode == 61 ||
              e.osError?.errorCode == 111 ||
              '${e.message}${e.osError}'.toLowerCase().contains('refused');
          return (p, refused ? 'closed' : 'filtered', sw.elapsedMilliseconds);
        }
      }(),
  ]);
  final open = results.where((r) => r.$2 == 'open').length;
  return KitResult([
    for (final (p, state, ms) in results)
      KitLine(
        '$state${state == 'open' ? ' · ${ms}ms' : ''}  ${wellKnownPort(p)}',
        key: ':$p',
        tone: state == 'open' ? KitTone.good : (state == 'closed' ? KitTone.dim : KitTone.warn),
      ),
  ], summary: '$host · $open of ${targets.length} open');
}

String wellKnownPort(int p) =>
    const {
      21: 'ftp',
      22: 'ssh',
      25: 'smtp',
      53: 'dns',
      80: 'http',
      110: 'pop3',
      143: 'imap',
      443: 'https',
      465: 'smtps',
      587: 'submission',
      993: 'imaps',
      3000: 'web/grafana',
      3306: 'mysql',
      5432: 'postgres',
      5672: 'amqp',
      6379: 'redis',
      8080: 'http-alt',
      8443: 'https-alt',
      9090: 'prometheus',
      9200: 'elasticsearch',
      11211: 'memcached',
      27017: 'mongodb',
      2375: 'docker (no tls!)',
      2376: 'docker',
    }[p] ??
    '';
