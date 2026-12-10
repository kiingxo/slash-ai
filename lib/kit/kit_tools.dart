import 'package:flutter/material.dart';

import '../ops/scheduled.dart' show describeCron;
import 'decode.dart';
import 'net.dart';
import 'remote.dart';
import 'sockets.dart';

enum KitGroup {
  recon('recon', 'From this phone, or from any of your servers'),
  probe('probe', 'Run on a server over SSH'),
  decode('decode', 'Offline. Nothing leaves the phone');

  const KitGroup(this.label, this.blurb);

  final String label;
  final String blurb;
}

/// Where a tool runs: the phone, a server, or both.
class KitRun {
  const KitRun(this.input, {this.serverName, this.exec});

  final String input;

  /// Set when running from a server.
  final String? serverName;

  /// Runs a shell command on that server and returns stdout+stderr.
  final Future<String> Function(String command)? exec;

  bool get remote => exec != null;
}

class KitTool {
  const KitTool({
    required this.id,
    required this.title,
    required this.blurb,
    required this.icon,
    required this.group,
    required this.hint,
    required this.run,
    this.phone = true,
    this.server = false,
    this.example = '',
    this.needsInput = true,
  });

  final String id;
  final String title;
  final String blurb;
  final IconData icon;
  final KitGroup group;
  final String hint;
  final String example;
  final bool phone;
  final bool server;
  final bool needsInput;
  final Future<KitResult> Function(KitRun run) run;
}

List<int> _ports(String s) {
  final out = <int>[];
  for (final part in s.split(RegExp(r'[,\s]+'))) {
    final r = RegExp(r'^(\d+)-(\d+)$').firstMatch(part);
    if (r != null) {
      final a = int.parse(r[1]!), b = int.parse(r[2]!);
      for (var p = a; p <= b && out.length < 32; p++) {
        out.add(p);
      }
    } else if (int.tryParse(part) != null) {
      out.add(int.parse(part));
    }
  }
  return out.where((p) => p > 0 && p < 65536).toList();
}

const _commonPorts = [22, 80, 443, 3000, 3306, 5432, 6379, 8080, 8443, 9090, 9200, 27017, 2375];

Future<KitResult> _remote(KitRun r, String probe, String target) async {
  final out = await r.exec!(remoteProbeScript(probe, target));
  return parseRemoteProbe(probe, r.serverName ?? 'server', target, out);
}

final kitTools = <KitTool>[
  KitTool(
    id: 'dns',
    title: 'DNS',
    blurb: 'Every record, plus SPF and DMARC',
    icon: Icons.travel_explore_rounded,
    group: KitGroup.recon,
    hint: 'domain',
    example: 'example.com',
    server: true,
    run: (r) => r.remote ? _remote(r, 'dns', hostOf(r.input)) : dnsLookup(r.input),
  ),
  KitTool(
    id: 'http',
    title: 'HTTP probe',
    blurb: 'Redirects, timing, security headers',
    icon: Icons.http_rounded,
    group: KitGroup.recon,
    hint: 'url',
    example: 'https://example.com',
    server: true,
    run: (r) => r.remote ? _remote(r, 'http', r.input.trim()) : httpProbe(r.input),
  ),
  KitTool(
    id: 'tls',
    title: 'TLS',
    blurb: 'Certificate, issuer, expiry, trust',
    icon: Icons.lock_outline_rounded,
    group: KitGroup.recon,
    hint: 'host[:port]',
    example: 'example.com',
    run: (r) => tlsInspect(r.input),
  ),
  KitTool(
    id: 'ports',
    title: 'Ports',
    blurb: 'Open, closed or filtered',
    icon: Icons.settings_input_component_outlined,
    group: KitGroup.recon,
    hint: 'host  ports (22,80,443 or 8000-8010)',
    example: 'example.com 22,80,443',
    server: true,
    run: (r) {
      final parts = r.input.trim().split(RegExp(r'\s+'));
      final ports = parts.length > 1 ? _ports(parts.skip(1).join(',')) : _commonPorts;
      if (r.remote) {
        if (ports.length != 1) throw ArgumentError('From a server, check one port: host 5432');
        return _remote(r, 'port', '${hostOf(parts.first)}:${ports.single}');
      }
      return portCheck(parts.first, ports);
    },
  ),
  KitTool(
    id: 'whois',
    title: 'Whois',
    blurb: 'Domain expiry, registrar, IP owner',
    icon: Icons.badge_outlined,
    group: KitGroup.recon,
    hint: 'domain or IP',
    example: 'example.com',
    run: (r) => rdapLookup(r.input),
  ),
  KitTool(
    id: 'ip',
    title: 'Where am I',
    blurb: 'Public IP and edge location',
    icon: Icons.my_location_rounded,
    group: KitGroup.recon,
    hint: '',
    needsInput: false,
    server: true,
    run: (r) async {
      if (!r.remote) return whereAmI();
      final out = await r.exec!('curl -s --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>&1');
      final kv = {
        for (final l in out.split('\n'))
          if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1),
      };
      return KitResult([
        KitLine(kv['ip'] ?? '?', key: 'public ip', tone: KitTone.accent),
        KitLine('${kv['loc'] ?? '?'} via Cloudflare ${kv['colo'] ?? ''}', key: 'location'),
      ], summary: '${r.serverName} egresses as ${kv['ip'] ?? '?'}');
    },
  ),
  KitTool(
    id: 'ping',
    title: 'Ping',
    blurb: 'Latency and loss from a server',
    icon: Icons.network_ping_rounded,
    group: KitGroup.probe,
    hint: 'host',
    example: '1.1.1.1',
    phone: false,
    server: true,
    run: (r) => _remote(r, 'ping', hostOf(r.input)),
  ),
  KitTool(
    id: 'trace',
    title: 'Trace',
    blurb: 'Every hop, with mtr when installed',
    icon: Icons.route_rounded,
    group: KitGroup.probe,
    hint: 'host',
    example: 'example.com',
    phone: false,
    server: true,
    run: (r) => _remote(r, 'trace', hostOf(r.input)),
  ),
  KitTool(
    id: 'jwt',
    title: 'JWT',
    blurb: 'Claims and expiry, unverified',
    icon: Icons.key_rounded,
    group: KitGroup.decode,
    hint: 'token',
    run: (r) async => decodeJwt(r.input),
  ),
  KitTool(
    id: 'transform',
    title: 'Encode',
    blurb: 'base64, hex, url, hashes',
    icon: Icons.transform_rounded,
    group: KitGroup.decode,
    hint: 'text',
    run: (r) async => transforms(r.input),
  ),
  KitTool(
    id: 'cidr',
    title: 'CIDR',
    blurb: 'Ranges, masks, host counts',
    icon: Icons.lan_outlined,
    group: KitGroup.decode,
    hint: '10.0.0.0/22',
    example: '10.0.0.0/22',
    run: (r) async => cidr(r.input),
  ),
  KitTool(
    id: 'time',
    title: 'Time',
    blurb: 'Unix ↔ ISO, relative',
    icon: Icons.schedule_rounded,
    group: KitGroup.decode,
    hint: 'unix time or date (empty = now)',
    needsInput: false,
    run: (r) async => timeConvert(r.input),
  ),
  KitTool(
    id: 'cron',
    title: 'Cron',
    blurb: 'Read a schedule in plain words',
    icon: Icons.event_repeat_rounded,
    group: KitGroup.decode,
    hint: '*/5 * * * *',
    example: '30 2 * * 1-5',
    run: (r) async {
      final d = describeCron(r.input.trim());
      return KitResult([
        KitLine(d, key: 'runs', tone: d == r.input.trim() ? KitTone.warn : KitTone.accent),
      ], summary: d);
    },
  ),
  KitTool(
    id: 'secret',
    title: 'Secrets',
    blurb: 'Passwords, tokens, UUIDs',
    icon: Icons.password_rounded,
    group: KitGroup.decode,
    hint: 'length (default 32)',
    needsInput: false,
    run: (r) async => generate(length: (int.tryParse(r.input.trim()) ?? 32).clamp(8, 128)),
  ),
];

KitTool? kitTool(String id) => kitTools.where((t) => t.id == id).firstOrNull;
