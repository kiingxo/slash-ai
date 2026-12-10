import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:slash/core/storage/prefs.dart';
import 'package:slash/ops/alerts/alert_models.dart';
import 'package:slash/ops/alerts/uptime.dart';

void main() {
  test('records availability per day and computes windows', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [prefsProvider.overrideWithValue(Prefs(prefs))]);
    addTearDown(c.dispose);
    const rule = AlertRule(id: 'r1', kind: AlertKind.http, target: 'https://x.dev/health');
    const cpu = AlertRule(id: 'r2', kind: AlertKind.cpu, threshold: 90);
    final store = c.read(uptimeProvider.notifier);
    final day1 = DateTime(2026, 12, 8, 10);
    final day2 = DateTime(2026, 12, 10, 10);
    for (var i = 0; i < 9; i++) {
      store.record([(rule, null, const CheckSample(status: SampleStatus.ok, value: 100))], at: day1);
    }
    store.record([(rule, null, const CheckSample(status: SampleStatus.bad))], at: day1);
    store.record([(rule, null, const CheckSample(status: SampleStatus.ok, value: 300)), (cpu, 's1', const CheckSample(status: SampleStatus.bad, value: 99))], at: day2);
    final s = c.read(uptimeProvider)[incidentKey('r1', null)]!;
    expect(c.read(uptimeProvider).length, 1, reason: 'cpu is not an availability check');
    expect(s.uptime(1, now: day2), 1.0);
    expect(s.uptime(7, now: day2), closeTo(10 / 11, 1e-9));
    final w = s.window(3, now: day2);
    expect(w.map((d) => d?.total), [10, null, 1]);
    expect(w.first!.latencyAvg, 100);
    expect(s.recent.length, 10);
  });

  test('series survive a JSON round trip', () {
    final s = UptimeSeries(key: 'phone:r1', days: [UptimeDay(day: 20000, ok: 5, bad: 1, latencySum: 500, latencyCount: 5, latencyMax: 180)], recent: const [90, 110]);
    final back = UptimeSeries.fromJson(s.key, s.toJson());
    expect(back.days.single.ratio, closeTo(5 / 6, 1e-9));
    expect(back.days.single.latencyMax, 180);
    expect(back.recent, [90, 110]);
  });
}
