import 'package:flutter_test/flutter_test.dart';
import 'package:slash/features/ops/tunnels.dart';

void main() {
  test('parseListening reads ss output, dedupes ports and flags loopback', () {
    const out = '''
LISTEN 0      511        127.0.0.1:3000      0.0.0.0:*    users:(("grafana",pid=811,fd=9))
LISTEN 0      4096         0.0.0.0:22        0.0.0.0:*    users:(("sshd",pid=1,fd=3))
LISTEN 0      511          [::]:80           [::]:*       users:(("nginx",pid=9,fd=7))
LISTEN 0      511          0.0.0.0:80        0.0.0.0:*    users:(("nginx",pid=9,fd=6))
LISTEN 0      244        127.0.0.1:5432      0.0.0.0:*
''';
    final ports = parseListening(out);
    expect(ports.map((p) => p.port), [22, 80, 3000, 5432]);
    final grafana = ports.firstWhere((p) => p.port == 3000);
    expect(grafana.localOnly, isTrue);
    expect(grafana.process, 'grafana');
    expect(grafana.http, isTrue);
    expect(ports.firstWhere((p) => p.port == 5432).http, isFalse);
  });
}
