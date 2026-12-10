import '../../../kit/kit_tools.dart';
import '../../../ops/models.dart';
import '../tool.dart';
import 'github_tools.dart' show fnTool;

/// Network recon for the agent, from the phone or from any server.
List<AgentTool> kitAgentTools({
  required List<ServerProfile> servers,
  required Future<String> Function(String serverId, String command) exec,
}) {
  final names = [for (final s in servers) s.name];

  KitRun runFor(Map<String, Object?> input, String text) {
    final from = input.opt('from_server');
    if (from == null || from.isEmpty) return KitRun(text);
    final s = servers.firstWhere(
      (s) => s.name.toLowerCase() == from.toLowerCase() || s.host.toLowerCase() == from.toLowerCase(),
      orElse: () => throw ToolInputError('Unknown server "$from". Known: ${names.join(', ')}'),
    );
    return KitRun(text, serverName: s.name, exec: (cmd) => exec(s.id, cmd));
  }

  Future<String> go(String id, Map<String, Object?> input, String text) async {
    final r = await kitTool(id)!.run(runFor(input, text));
    return r.text.isEmpty ? '(no output)' : r.text;
  }

  final fromServer = {
    if (servers.isNotEmpty)
      'from_server': str(
        'Run from this server instead of the phone, to see the network from where the service lives.',
        oneOf: names,
      ),
  };

  return [
    fnTool(
      name: 'dns_lookup',
      description: 'All DNS records for a domain (A, AAAA, CNAME, MX, NS, TXT, CAA, SOA) with SPF/DMARC checks, via DNS-over-HTTPS from the phone, or dig from a server.',
      parameters: schema({'domain': str('Domain name.'), ...fromServer}, required: ['domain']),
      label: (i) => 'dns ${i['domain']}${i['from_server'] == null ? '' : ' @${i['from_server']}'}',
      run: (i) => go('dns', i, i.need('domain')),
    ),
    fnTool(
      name: 'http_probe',
      description: 'One HTTP request: redirect chain, status, time to first byte, server headers and a security-header grade. From a server it gives per-phase timing (dns, connect, tls, first byte).',
      parameters: schema({'url': str('URL or host.'), ...fromServer}, required: ['url']),
      label: (i) => 'http ${i['url']}${i['from_server'] == null ? '' : ' @${i['from_server']}'}',
      run: (i) => go('http', i, i.need('url')),
    ),
    fnTool(
      name: 'tls_inspect',
      description: 'TLS handshake to host[:port]: whether the certificate is trusted for the name, subject, issuer, validity and days to expiry, ALPN.',
      parameters: schema({'host': str('host or host:port (default 443).')}, required: ['host']),
      label: (i) => 'tls ${i['host']}',
      run: (i) => go('tls', const {}, i.need('host')),
    ),
    fnTool(
      name: 'port_check',
      description: 'TCP connect check. From the phone: up to 32 ports ("22,80,443" or "8000-8010"). From a server: exactly one port. Only check hosts you operate.',
      parameters: schema(
        {'host': str('Host or IP.'), 'ports': str('Ports, e.g. "22,80,443".'), ...fromServer},
        required: ['host'],
      ),
      label: (i) => 'ports ${i['host']} ${i['ports'] ?? ''}',
      run: (i) => go('ports', i, '${i.need('host')} ${i.opt('ports') ?? ''}'.trim()),
    ),
    fnTool(
      name: 'whois',
      description: 'RDAP registration data: domain registrar, expiry countdown, nameservers and status; or the network that owns an IP.',
      parameters: schema({'query': str('Domain or IP.')}, required: ['query']),
      label: (i) => 'whois ${i['query']}',
      run: (i) => go('whois', const {}, i.need('query')),
    ),
    if (servers.isNotEmpty)
      fnTool(
        name: 'net_probe',
        description:
            'Network path from one of your servers: ping (latency and loss) or trace (every hop, mtr when installed).',
        parameters: schema(
          {
            'probe': str('Which probe.', oneOf: ['ping', 'trace']),
            'target': str('Host or IP.'),
            'from_server': str('Server to run it on.', oneOf: names),
          },
          required: ['probe', 'target', 'from_server'],
        ),
        label: (i) => '${i['probe']} ${i['target']} @${i['from_server']}',
        run: (i) => go(i.need('probe'), i, i.need('target')),
      ),
  ];
}
