import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'alert_models.dart';
import 'channel_payloads.dart';

@immutable
class SendResult {
  const SendResult(this.channel, {this.status, this.error});

  final AlertChannel channel;
  final int? status;
  final String? error;

  bool get ok => error == null && status != null && status! >= 200 && status! < 300;

  String get summary => ok ? 'HTTP $status' : (error ?? 'HTTP $status');
}

/// Posts channel requests with retry and backoff on 429 / 5xx.
class ChannelSender {
  ChannelSender(this._client, {this.attempts = 3, this.baseDelay = const Duration(seconds: 1)});

  final http.Client _client;
  final int attempts;
  final Duration baseDelay;

  Future<SendResult> send(AlertChannel channel, ChannelRequest req) async {
    String? lastError;
    int? lastStatus;
    for (var i = 0; i < attempts; i++) {
      if (i > 0) await Future<void>.delayed(baseDelay * (1 << (i - 1)));
      try {
        final res = await _client
            .post(req.url, headers: req.headers, body: req.body)
            .timeout(const Duration(seconds: 15));
        lastStatus = res.statusCode;
        if (res.statusCode >= 200 && res.statusCode < 300) return SendResult(channel, status: res.statusCode);
        final snippet = res.body.length > 160 ? '${res.body.substring(0, 160)}…' : res.body;
        lastError = 'HTTP ${res.statusCode}${snippet.trim().isEmpty ? '' : ': ${snippet.trim()}'}';
        if (res.statusCode != 429 && res.statusCode < 500) break;
      } on TimeoutException {
        lastError = 'Timed out';
      } catch (e) {
        lastError = '$e';
      }
    }
    return SendResult(channel, status: lastStatus, error: lastError);
  }

  /// Sends [m] to every channel that accepts its severity (tests go to all
  /// enabled channels).
  Future<List<SendResult>> broadcast(List<AlertChannel> channels, AlertMessage m) async {
    final targets = channels.where(
      (c) => c.configured && (m.state == MessageState.test ? c.enabled : c.accepts(m.severity)),
    );
    return Future.wait([for (final c in targets) send(c, buildChannelRequest(c, m))]);
  }

  /// "Send test" for one channel.
  Future<SendResult> test(AlertChannel channel, DateTime now) async {
    SendResult? last;
    for (final req in buildTestRequests(channel, now)) {
      last = await send(channel, req);
      if (!last.ok) return last;
    }
    return last!;
  }
}

/// Which message goes to which channel: severity-filtered, and grouped into
/// one message per host and state, except PagerDuty which needs one event
/// per rule so dedup keys line up with later resolves.
List<(AlertChannel, AlertMessage)> planDeliveries(List<AlertChannel> channels, List<AlertMessage> messages) {
  final out = <(AlertChannel, AlertMessage)>[];
  for (final c in channels) {
    if (!c.configured) continue;
    final accepted = messages.where((m) => c.accepts(m.severity)).toList();
    if (c.type == ChannelType.pagerduty) {
      out.addAll([for (final m in accepted) (c, m)]);
      continue;
    }
    final groups = <(String, MessageState), List<AlertMessage>>{};
    for (final m in accepted) {
      (groups[(m.server, m.state)] ??= []).add(m);
    }
    out.addAll([for (final g in groups.values) (c, AlertMessage.group(g))]);
  }
  return out;
}
