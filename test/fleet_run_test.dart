import 'package:flutter_test/flutter_test.dart';
import 'package:slash/features/ops/fleet_run_page.dart';

void main() {
  test('normalizeOutput hides what legitimately differs between hosts', () {
    final a = normalizeOutput(' 21:03:11 up 41 days,  load average: 0.10\nlistening on 10.0.4.12:8080 pid 2211 took 12ms');
    final b = normalizeOutput(' 21:03:12 up 41 days,  load average: 0.10\nlistening on 10.0.4.13:8080 pid 991 took 9ms');
    expect(a, b);
  });

  test('real differences survive normalization', () {
    expect(normalizeOutput('worker_connections 1024;'), isNot(normalizeOutput('worker_connections 4096;')));
  });
}
