/// Pure request builders for every notification channel. The phone sends
/// these directly; the watchdog generator renders the same builders with
/// placeholder values into templates, so both paths share one wire format.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'alert_models.dart';

enum MessageState { firing, resolved, test }

/// A rendered notification, independent of the destination.
@immutable
class AlertMessage {
  const AlertMessage({
    required this.state,
    required this.severity,
    required this.title,
    required this.text,
    required this.server,
    required this.rule,
    required this.value,
    required this.at,
    required this.dedupKey,
  });

  final MessageState state;
  final Severity severity;
  final String title;
  final String text;
  final String server;
  final String rule;
  final String value;

  /// ISO-8601 UTC timestamp.
  final String at;
  final String dedupKey;

  /// "[CRITICAL] web-1: Disk / > 85%" / "[RESOLVED] …". ASCII separators so
  /// the title survives HTTP headers (ntfy).
  static String titleFor(MessageState state, Severity severity, String server, String rule) {
    final tag = switch (state) {
      MessageState.firing => severity.label,
      MessageState.resolved => 'RESOLVED',
      MessageState.test => 'TEST',
    };
    return '[$tag] ${server.isEmpty ? '' : '$server: '}$rule';
  }

  factory AlertMessage.test(DateTime now) => AlertMessage(
    state: MessageState.test,
    severity: Severity.info,
    title: titleFor(MessageState.test, Severity.info, 'Slash', 'Channel test'),
    text: 'If you can read this, alerts from Slash will arrive here.',
    server: 'Slash',
    rule: 'Channel test',
    value: 'ok',
    at: now.toUtc().toIso8601String(),
    dedupKey: 'slash:test',
  );

  /// Several transitions on one host in one cycle, sent as a single message.
  factory AlertMessage.group(List<AlertMessage> parts) {
    assert(parts.isNotEmpty);
    if (parts.length == 1) return parts.single;
    final worst = parts.map((m) => m.severity).reduce((a, b) => a.index >= b.index ? a : b);
    final first = parts.first;
    final firing = first.state == MessageState.firing;
    final what = '${parts.length} alerts ${firing ? 'firing' : 'resolved'}';
    return AlertMessage(
      state: first.state,
      severity: worst,
      title: titleFor(first.state, worst, first.server, what),
      text: [for (final m in parts) '- ${m.rule}: ${m.text}'].join('\n'),
      server: first.server,
      rule: what,
      value: '${parts.length}',
      at: first.at,
      dedupKey: '${first.dedupKey.split(':').first}:group',
    );
  }
}

/// Placeholder tokens substituted by the watchdog at send time.
abstract final class Placeholder {
  static const title = '@@TITLE@@';
  static const text = '@@TEXT@@';
  static const server = '@@SERVER@@';
  static const rule = '@@RULE@@';
  static const value = '@@VALUE@@';
  static const at = '@@TIME@@';
  static const key = '@@KEY@@';

  static AlertMessage message(MessageState state, Severity severity) => AlertMessage(
    state: state,
    severity: severity,
    title: title,
    text: text,
    server: server,
    rule: rule,
    value: value,
    at: at,
    dedupKey: key,
  );
}

/// How placeholder values must be escaped inside a template body.
enum BodyEscape { json, jsonHtml, raw }

@immutable
class ChannelRequest {
  const ChannelRequest({
    required this.url,
    required this.headers,
    required this.body,
    this.escape = BodyEscape.json,
    this.hmacSecret,
  });

  final Uri url;
  final Map<String, String> headers;
  final String body;
  final BodyEscape escape;

  /// Set when the body must be signed at send time (templates only).
  final String? hmacSecret;
}

String _cut(String s, int max) => s.length <= max ? s : '${s.substring(0, max - 1)}…';

String htmlEscape(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/// Header-safe: printable ASCII only.
String headerSafe(String s) => s.replaceAll(RegExp(r'[^\x20-\x7E]'), '').trim();

/// `sha256=<hex>` HMAC of [body], sent as `X-Slash-Signature`.
String signBody(String secret, String body) => 'sha256=${Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(body))}';

/// Colours per state/severity (Discord embeds, Slack fallbacks).
int messageColor(MessageState state, Severity severity) => switch (state) {
  MessageState.resolved => 0x6FCF8A,
  MessageState.test => 0xFF6B2C,
  MessageState.firing => switch (severity) {
    Severity.critical => 0xF0506E,
    Severity.warning => 0xF2C14E,
    Severity.info => 0x6CB6FF,
  },
};

/// Parses "Name: value" lines.
Map<String, String> parseHeaderLines(String raw) => {
  for (final line in raw.split('\n'))
    if (line.contains(':') && line.split(':').first.trim().isNotEmpty)
      line.substring(0, line.indexOf(':')).trim(): line.substring(line.indexOf(':') + 1).trim(),
};

const _json = {'Content-Type': 'application/json'};

/// Builds the HTTP request for [channel]. With [sign] false (templates) the
/// generic webhook's HMAC is left to the sender via [ChannelRequest.hmacSecret].
ChannelRequest buildChannelRequest(AlertChannel channel, AlertMessage m, {bool sign = true}) {
  final footer = '${m.server} · ${m.severity.label} · ${m.at}';
  switch (channel.type) {
    case ChannelType.slack:
      return ChannelRequest(
        url: Uri.parse(channel.field('url')),
        headers: _json,
        body: jsonEncode({
          'text': _cut(m.title, 300),
          'blocks': [
            {
              'type': 'header',
              'text': {'type': 'plain_text', 'text': _cut(m.title, 150)},
            },
            {
              'type': 'section',
              'text': {'type': 'plain_text', 'text': _cut(m.text, 2900)},
            },
            {
              'type': 'context',
              'elements': [
                {'type': 'plain_text', 'text': footer},
              ],
            },
          ],
        }),
      );
    case ChannelType.teams:
      final color = switch (m.state) {
        MessageState.resolved => 'Good',
        MessageState.test => 'Accent',
        MessageState.firing => switch (m.severity) {
          Severity.critical => 'Attention',
          Severity.warning => 'Warning',
          Severity.info => 'Accent',
        },
      };
      return ChannelRequest(
        url: Uri.parse(channel.field('url')),
        headers: _json,
        body: jsonEncode({
          'type': 'message',
          'attachments': [
            {
              'contentType': 'application/vnd.microsoft.card.adaptive',
              'contentUrl': null,
              'content': {
                r'$schema': 'http://adaptivecards.io/schemas/adaptive-card.json',
                'type': 'AdaptiveCard',
                'version': '1.2',
                'body': [
                  {
                    'type': 'TextBlock',
                    'text': m.title,
                    'weight': 'Bolder',
                    'size': 'Medium',
                    'color': color,
                    'wrap': true,
                  },
                  {'type': 'TextBlock', 'text': _cut(m.text, 4000), 'wrap': true},
                  {
                    'type': 'FactSet',
                    'facts': [
                      {'title': 'Server', 'value': m.server},
                      {'title': 'Severity', 'value': m.severity.label},
                      {'title': 'Value', 'value': m.value},
                      {'title': 'Time', 'value': m.at},
                    ],
                  },
                ],
              },
            },
          ],
        }),
      );
    case ChannelType.discord:
      return ChannelRequest(
        url: Uri.parse(channel.field('url')),
        headers: _json,
        body: jsonEncode({
          'username': 'Slash',
          'embeds': [
            {
              'title': _cut(m.title, 256),
              'description': _cut(m.text, 4000),
              'color': messageColor(m.state, m.severity),
              'fields': [
                {'name': 'Server', 'value': m.server.isEmpty ? '-' : m.server, 'inline': true},
                {'name': 'Severity', 'value': m.severity.label, 'inline': true},
                {'name': 'Value', 'value': m.value.isEmpty ? '-' : m.value, 'inline': true},
              ],
              'timestamp': m.at,
            },
          ],
        }),
      );
    case ChannelType.telegram:
      return ChannelRequest(
        url: Uri.https('api.telegram.org', '/bot${channel.field('token')}/sendMessage'),
        headers: _json,
        escape: BodyEscape.jsonHtml,
        body: jsonEncode({
          'chat_id': channel.field('chat'),
          'parse_mode': 'HTML',
          'disable_web_page_preview': true,
          'text': _cut('<b>${htmlEscape(m.title)}</b>\n${htmlEscape(m.text)}\n<i>${htmlEscape(footer)}</i>', 4096),
        }),
      );
    case ChannelType.ntfy:
      final token = channel.field('token');
      return ChannelRequest(
        url: Uri.parse(channel.field('url')),
        escape: BodyEscape.raw,
        headers: {
          'Content-Type': 'text/plain; charset=utf-8',
          'Title': headerSafe(m.title),
          'Priority': switch (m.state) {
            MessageState.firing => switch (m.severity) {
              Severity.critical => '5',
              Severity.warning => '4',
              Severity.info => '3',
            },
            _ => '3',
          },
          'Tags': 'slash,${m.state == MessageState.firing ? m.severity.name : m.state.name}',
          if (token.isNotEmpty) 'Authorization': 'Bearer $token',
        },
        body: '${m.text}\n$footer',
      );
    case ChannelType.pagerduty:
      final resolve = m.state == MessageState.resolved;
      return ChannelRequest(
        url: Uri.parse('https://events.pagerduty.com/v2/enqueue'),
        headers: _json,
        body: jsonEncode({
          'routing_key': channel.field('key'),
          'event_action': resolve ? 'resolve' : 'trigger',
          'dedup_key': m.dedupKey,
          if (!resolve)
            'payload': {
              'summary': _cut(m.title, 1024),
              'source': m.server.isEmpty ? 'slash' : m.server,
              'severity': m.severity.name,
              'timestamp': m.at,
              'component': m.rule,
              'custom_details': {'value': m.value, 'detail': m.text},
            },
          'client': 'Slash',
        }),
      );
    case ChannelType.webhook:
      final body = jsonEncode({
        'source': 'slash',
        'event': 'alert.${m.state.name}',
        'severity': m.severity.name,
        'title': m.title,
        'text': m.text,
        'server': m.server,
        'rule': m.rule,
        'value': m.value,
        'dedup_key': m.dedupKey,
        'at': m.at,
      });
      final secret = channel.field('secret');
      return ChannelRequest(
        url: Uri.parse(channel.field('url')),
        body: body,
        hmacSecret: secret.isEmpty ? null : secret,
        headers: {
          ...parseHeaderLines(channel.field('headers')),
          'Content-Type': 'application/json',
          'X-Slash-Event': 'alert.${m.state.name}',
          if (sign && secret.isNotEmpty) 'X-Slash-Signature': signBody(secret, body),
        },
      );
  }
}

/// PagerDuty "Send test" needs a trigger and a matching resolve.
List<ChannelRequest> buildTestRequests(AlertChannel channel, DateTime now) {
  final m = AlertMessage.test(now);
  final first = buildChannelRequest(channel, m);
  if (channel.type != ChannelType.pagerduty) return [first];
  final resolve = AlertMessage(
    state: MessageState.resolved,
    severity: m.severity,
    title: m.title,
    text: m.text,
    server: m.server,
    rule: m.rule,
    value: m.value,
    at: m.at,
    dedupKey: m.dedupKey,
  );
  return [first, buildChannelRequest(channel, resolve)];
}
