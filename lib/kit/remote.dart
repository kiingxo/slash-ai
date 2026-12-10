/// Probes that run on one of your servers over SSH, to see the network
/// from where your service lives rather than from the phone.
library;

import '../ops/parsers.dart' show shellQuote;
import 'net.dart';

/// Shell for each remote probe. [target] is quoted by the caller.
String remoteProbeScript(String probe, String target) {
  final q = shellQuote(target);
  return switch (probe) {
    'ping' => 'ping -c 5 -i 0.3 -W 2 $q 2>&1 || ping -c 5 $q 2>&1',
    'trace' =>
      'if command -v mtr >/dev/null; then mtr -rwbc 5 $q 2>&1; '
          'elif command -v traceroute >/dev/null; then traceroute -n -w 2 -q 1 $q 2>&1; '
          'elif command -v tracepath >/dev/null; then tracepath -n $q 2>&1; else echo "install mtr or traceroute"; fi',
    'dns' =>
      'if command -v dig >/dev/null; then for t in A AAAA CNAME MX NS TXT CAA; do dig +short +time=3 $q \$t | sed "s/^/\$t /"; done; '
          'echo "resolver \$(awk \'/^nameserver/{print \$2; exit}\' /etc/resolv.conf)"; else getent ahosts $q; fi',
    'http' =>
      'curl -sS -o /dev/null -L --max-time 20 -w "status %{http_code}\\ndns %{time_namelookup}\\nconnect %{time_connect}\\ntls %{time_appconnect}\\nfirst_byte %{time_starttransfer}\\ntotal %{time_total}\\nremote %{remote_ip}:%{remote_port}\\nhttp %{http_version}\\nredirects %{num_redirects}\\n" '
          '${shellQuote(target.contains('://') ? target : 'https://$target')} 2>&1',
    'port' => () {
      final m = RegExp(r'^(.+?):(\d+)$').firstMatch(target.trim());
      if (m == null) throw ArgumentError('Use host:port');
      final h = shellQuote(m[1]!), p = m[2]!;
      return 'if command -v nc >/dev/null; then nc -zv -w 3 $h $p 2>&1; '
          'else timeout 4 bash -c "</dev/tcp/\$0/\$1" $h $p 2>&1 && echo "open" || echo "closed or filtered"; fi';
    }(),
    _ => throw ArgumentError('Unknown probe $probe'),
  };
}

/// Turns raw probe output into console lines, with a verdict where we can.
KitResult parseRemoteProbe(String probe, String server, String target, String out) {
  final lines = out.trimRight().split('\n').where((l) => l.trim().isNotEmpty).toList();
  switch (probe) {
    case 'ping':
      final loss = RegExp(r'([\d.]+)% packet loss').firstMatch(out)?.group(1);
      final rtt = RegExp(r'= [\d.]+/([\d.]+)/([\d.]+)').firstMatch(out);
      final lossV = double.tryParse(loss ?? '') ?? 100;
      return KitResult(
        [for (final l in lines) KitLine(l, tone: l.contains('time=') ? KitTone.plain : KitTone.dim)],
        summary: lossV >= 100
            ? '$target unreachable from $server'
            : '$server → $target · avg ${rtt?.group(1) ?? '?'}ms, max ${rtt?.group(2) ?? '?'}ms, $loss% loss',
      );
    case 'http':
      final kv = {
        for (final l in lines)
          if (l.contains(' ')) l.substring(0, l.indexOf(' ')): l.substring(l.indexOf(' ') + 1),
      };
      double? ms(String k) => double.tryParse(kv[k] ?? '') == null ? null : double.parse(kv[k]!) * 1000;
      final status = int.tryParse(kv['status'] ?? '') ?? 0;
      final phases = <KitLine>[];
      var prev = 0.0;
      for (final k in ['dns', 'connect', 'tls', 'first_byte', 'total']) {
        final v = ms(k);
        if (v == null || (k == 'tls' && v == 0)) continue;
        phases.add(
          KitLine(
            '${v.round()}ms  (+${(v - prev).round()})',
            key: k.replaceAll('_', ' '),
            tone: v - prev > 500 ? KitTone.warn : KitTone.plain,
          ),
        );
        prev = v;
      }
      if (status == 0) {
        return KitResult([
          for (final l in lines) KitLine(l, tone: KitTone.bad),
        ], summary: '$server could not reach $target');
      }
      return KitResult([
        KitLine('$status', key: 'status', tone: status < 400 ? KitTone.good : KitTone.bad),
        ...phases,
        for (final k in ['remote', 'http', 'redirects'])
          if (kv[k] != null) KitLine(kv[k]!, key: k, tone: KitTone.dim),
      ], summary: '$server → $target · $status in ${ms('total')?.round() ?? '?'}ms');
    case 'port':
      final open = RegExp(r'succeeded|open|Connected', caseSensitive: false).hasMatch(out) && !out.contains('closed');
      return KitResult([
        for (final l in lines) KitLine(l, tone: KitTone.dim),
      ], summary: '$target is ${open ? 'open' : 'closed or filtered'} from $server');
    case 'trace':
      bool silent(String l) =>
          l.contains('???') || RegExp(r'^\s*\d+[.:|]?(\|--)?\s*(\*\s*)+$').hasMatch(l) || l.contains('no reply');
      final hops = lines.where((l) => RegExp(r'^\s*\d+[.:|]').hasMatch(l)).toList();
      final quiet = hops.where(silent).length;
      final reached = hops.isNotEmpty && !silent(hops.last);
      return KitResult(
        [
          for (final l in lines) KitLine(l, tone: silent(l) ? KitTone.dim : KitTone.plain),
          if (quiet > 0)
            KitLine(
              '$quiet of ${hops.length} hops did not answer. Many clouds drop these probes, so silent hops alone '
              'are not a fault; loss only matters if it continues to the last hop.',
              tone: KitTone.dim,
            ),
        ],
        summary:
            '$server → $target · ${hops.length} hops${quiet > 0 ? ', $quiet silent' : ''} · '
            '${reached ? 'destination answered' : 'destination did not answer'}',
      );
    default:
      return KitResult([for (final l in lines) KitLine(l)], summary: '$target from $server');
  }
}
