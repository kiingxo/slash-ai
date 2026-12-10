import 'dart:async';

import 'package:http/http.dart' as http;

import 'alert_models.dart';

/// Verdict for an HTTP check; mirrors the watchdog's `probe http`.
CheckSample httpVerdict(AlertRule rule, {int? status, required int latencyMs, String body = '', String? error}) {
  final url = rule.target.trim();
  final v = latencyMs.toDouble();
  SampleStatus bad() => SampleStatus.bad;
  if (status == null || status == 0) {
    return CheckSample(status: bad(), value: v, detail: '$url unreachable${error == null ? '' : ': $error'}');
  }
  if (rule.expectStatus > 0 && status != rule.expectStatus) {
    return CheckSample(status: bad(), value: v, detail: '$url returned $status (expected ${rule.expectStatus})');
  }
  if (rule.expectStatus == 0 && (status < 200 || status >= 400)) {
    return CheckSample(status: bad(), value: v, detail: '$url returned $status');
  }
  if (rule.bodyContains.isNotEmpty && !body.contains(rule.bodyContains)) {
    return CheckSample(status: bad(), value: v, detail: '$url body is missing "${rule.bodyContains}"');
  }
  if (rule.maxLatencyMs > 0 && latencyMs > rule.maxLatencyMs) {
    return CheckSample(status: bad(), value: v, detail: '$url slow: ${latencyMs}ms (limit ${rule.maxLatencyMs}ms)');
  }
  return CheckSample(status: SampleStatus.ok, value: v, detail: '$url $status in ${latencyMs}ms');
}

/// Runs an HTTP check from this device.
Future<CheckSample> runHttpCheck(http.Client client, AlertRule rule) async {
  final uri = Uri.tryParse(rule.target.trim());
  if (uri == null || !uri.hasAuthority) return CheckSample.noData('Invalid URL ${rule.target}');
  final watch = Stopwatch()..start();
  try {
    final res = await client.get(uri).timeout(Duration(seconds: rule.timeoutSeconds.clamp(1, 60)));
    return httpVerdict(rule, status: res.statusCode, latencyMs: watch.elapsedMilliseconds, body: res.body);
  } on TimeoutException {
    return httpVerdict(rule, latencyMs: watch.elapsedMilliseconds, error: 'timed out');
  } catch (e) {
    return httpVerdict(rule, latencyMs: watch.elapsedMilliseconds, error: '$e');
  }
}
