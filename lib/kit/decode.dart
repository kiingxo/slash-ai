/// Offline decoders and calculators. Nothing leaves the phone.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'net.dart';

String _b64urlDecode(String s) {
  var t = s.replaceAll('-', '+').replaceAll('_', '/');
  while (t.length % 4 != 0) {
    t += '=';
  }
  return utf8.decode(base64.decode(t), allowMalformed: true);
}

String _pretty(Object? j) => const JsonEncoder.withIndent('  ').convert(j);

/// Decodes a JWT without verifying it, and explains the time claims.
KitResult decodeJwt(String token, {DateTime? now}) {
  final parts = token.trim().replaceFirst(RegExp(r'^Bearer\s+', caseSensitive: false), '').split('.');
  if (parts.length < 2) throw ArgumentError('Not a JWT: expected header.payload.signature');
  final header = jsonDecode(_b64urlDecode(parts[0])) as Map<String, dynamic>;
  final payload = jsonDecode(_b64urlDecode(parts[1])) as Map<String, dynamic>;
  final t = now ?? DateTime.now();
  final lines = <KitLine>[];
  String? summary;
  for (final k in ['iat', 'nbf', 'exp']) {
    final v = payload[k];
    if (v is! num) continue;
    final at = DateTime.fromMillisecondsSinceEpoch(v.toInt() * 1000);
    final diff = at.difference(t);
    final rel = diff.isNegative ? '${_human(-diff)} ago' : 'in ${_human(diff)}';
    final expired = k == 'exp' && diff.isNegative;
    lines.add(KitLine('${at.toUtc().toIso8601String()}  ($rel)', key: k, tone: expired ? KitTone.bad : KitTone.plain));
    if (k == 'exp') summary = expired ? 'Expired $rel' : 'Valid, expires $rel';
  }
  if (header['alg'] == 'none') {
    lines.add(const KitLine('alg is "none": the token is unsigned', key: 'warning', tone: KitTone.bad));
  }
  for (final k in ['iss', 'sub', 'aud', 'scope']) {
    if (payload[k] != null) lines.add(KitLine('${payload[k]}', key: k, tone: KitTone.accent));
  }
  lines
    ..add(const KitLine('', tone: KitTone.dim))
    ..add(KitLine(_pretty(header), key: 'header', tone: KitTone.dim))
    ..add(KitLine(_pretty(payload), key: 'payload'));
  return KitResult(lines, summary: '${header['alg'] ?? '?'} · ${summary ?? 'no expiry'} · signature not verified');
}

String _human(Duration d) {
  if (d.inDays >= 2) return '${d.inDays}d';
  if (d.inHours >= 2) return '${d.inHours}h';
  if (d.inMinutes >= 2) return '${d.inMinutes}m';
  return '${d.inSeconds}s';
}

/// Every useful transform of the input at once.
KitResult transforms(String input) {
  final bytes = utf8.encode(input);
  final lines = <KitLine>[
    KitLine(base64.encode(bytes), key: 'base64'),
    KitLine(base64Url.encode(bytes).replaceAll('=', ''), key: 'base64url'),
    KitLine(Uri.encodeComponent(input), key: 'url'),
    KitLine(bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(), key: 'hex'),
  ];
  try {
    final dec = utf8.decode(base64.decode(base64.normalize(input.trim().replaceAll('-', '+').replaceAll('_', '/'))));
    if (dec.runes.every((r) => r >= 9 && r != 0xFFFD)) {
      lines.insert(0, KitLine(dec, key: 'from base64', tone: KitTone.good));
    }
  } on FormatException {
    // not base64
  }
  if (input.contains('%')) {
    try {
      lines.insert(0, KitLine(Uri.decodeComponent(input), key: 'url-decoded', tone: KitTone.good));
    } on ArgumentError {
      // ignore
    }
  }
  if (RegExp(r'^([0-9a-fA-F]{2})+$').hasMatch(input.trim())) {
    final hex = input.trim();
    final b = Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
    ]);
    lines.insert(0, KitLine(utf8.decode(b, allowMalformed: true), key: 'from hex', tone: KitTone.good));
  }
  lines
    ..add(const KitLine('', tone: KitTone.dim))
    ..add(KitLine(md5.convert(bytes).toString(), key: 'md5', tone: KitTone.dim))
    ..add(KitLine(sha1.convert(bytes).toString(), key: 'sha1', tone: KitTone.dim))
    ..add(KitLine(sha256.convert(bytes).toString(), key: 'sha256'))
    ..add(KitLine(sha512.convert(bytes).toString(), key: 'sha512', tone: KitTone.dim));
  return KitResult(lines, summary: '${bytes.length} bytes');
}

/// "10.0.0.0/22" → range, mask, host count.
KitResult cidr(String input) {
  final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)\.(\d+)(?:/(\d+))?$').firstMatch(input.trim());
  if (m == null) throw ArgumentError('Use an IPv4 address or CIDR like 10.0.0.0/22');
  final oct = [for (var i = 1; i <= 4; i++) int.parse(m[i]!)];
  if (oct.any((o) => o > 255)) throw ArgumentError('Octets go up to 255');
  final prefix = int.parse(m[5] ?? '32');
  if (prefix > 32) throw ArgumentError('Prefix goes up to 32');
  final ip = (oct[0] << 24) | (oct[1] << 16) | (oct[2] << 8) | oct[3];
  final mask = prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;
  final net = ip & mask;
  final bcast = net | (~mask & 0xFFFFFFFF);
  String dot(int v) => [(v >> 24) & 255, (v >> 16) & 255, (v >> 8) & 255, v & 255].join('.');
  final total = pow(2, 32 - prefix).toInt();
  final usable = prefix >= 31 ? total : total - 2;
  final private = (oct[0] == 10) || (oct[0] == 172 && oct[1] >= 16 && oct[1] <= 31) || (oct[0] == 192 && oct[1] == 168);
  return KitResult([
    KitLine('${dot(net)}/$prefix', key: 'network', tone: KitTone.accent),
    KitLine(dot(mask), key: 'netmask'),
    KitLine('${dot(prefix >= 31 ? net : net + 1)} – ${dot(prefix >= 31 ? bcast : bcast - 1)}', key: 'hosts'),
    KitLine(dot(bcast), key: 'broadcast'),
    KitLine('$usable usable of $total', key: 'size'),
    KitLine(
      private
          ? 'private (RFC 1918)'
          : (oct[0] == 100 && oct[1] >= 64 && oct[1] <= 127 ? 'CGNAT' : (oct[0] == 127 ? 'loopback' : 'public')),
      key: 'scope',
    ),
  ], summary: '${dot(net)}/$prefix · $usable hosts');
}

/// Unix seconds or millis ↔ ISO time.
KitResult timeConvert(String input, {DateTime? now}) {
  final s = input.trim();
  final t = now ?? DateTime.now();
  DateTime? at;
  final n = int.tryParse(s);
  if (s.isEmpty) {
    at = t;
  } else if (n != null) {
    at = DateTime.fromMillisecondsSinceEpoch(s.length >= 12 ? n : n * 1000, isUtc: true);
  } else {
    at = DateTime.tryParse(s);
  }
  if (at == null) throw ArgumentError('Give a unix timestamp or a date like 2026-12-10T21:00:00Z');
  final diff = at.difference(t);
  return KitResult([
    KitLine(at.toUtc().toIso8601String(), key: 'utc', tone: KitTone.accent),
    KitLine(at.toLocal().toString(), key: 'local'),
    KitLine('${at.millisecondsSinceEpoch ~/ 1000}', key: 'unix'),
    KitLine('${at.millisecondsSinceEpoch}', key: 'unix ms'),
    KitLine(diff.isNegative ? '${_human(-diff)} ago' : 'in ${_human(diff)}', key: 'relative'),
  ], summary: at.toUtc().toIso8601String());
}

/// Random secrets from the OS CSPRNG.
KitResult generate({int length = 32}) {
  final r = Random.secure();
  const alnum = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
  const symbols = '$alnum-_.~!@#%^*';
  String pick(String set, int n) =>
      String.fromCharCodes([for (var i = 0; i < n; i++) set.codeUnitAt(r.nextInt(set.length))]);
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  final uuid =
      '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  return KitResult([
    KitLine(pick(symbols, length), key: 'password', tone: KitTone.accent),
    KitLine(pick(alnum, length), key: 'alphanumeric'),
    KitLine(base64Url.encode(List<int>.generate(length, (_) => r.nextInt(256))).replaceAll('=', ''), key: 'token'),
    KitLine(
      List<int>.generate(length, (_) => r.nextInt(256)).map((x) => x.toRadixString(16).padLeft(2, '0')).join(),
      key: 'hex key',
    ),
    KitLine(uuid, key: 'uuid v4'),
  ], summary: 'Generated on this phone from the OS secure random source');
}
