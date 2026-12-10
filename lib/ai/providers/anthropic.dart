import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/net/sse.dart';
import '../llm.dart';

/// Claude via the Anthropic Messages API (streaming, tools, adaptive thinking).
class AnthropicClient implements LlmClient {
  AnthropicClient({
    required this.apiKey,
    required this.model,
    String? baseUrl,
    http.Client? httpClient,
  }) : baseUrl = (baseUrl == null || baseUrl.isEmpty)
           ? 'https://api.anthropic.com'
           : baseUrl,
       _http = httpClient ?? http.Client();

  final String apiKey;
  @override
  final String model;
  final String baseUrl;
  final http.Client _http;

  static const apiVersion = '2026-10-21';
  static const _fallbackBeta = 'server-side-fallback-2026-07-01';

  @override
  String get providerId => 'anthropic';

  /// Current-generation models take adaptive thinking and `effort`.
  bool get _modern => RegExp(
    r'claude-(opus|sonnet|haiku|fable|mythos)-(5|4-[678])',
  ).hasMatch(model);

  /// Models that support server-side refusal fallbacks.
  bool get _fallbacks => RegExp(
    r'^claude-(opus-5-5|opus-5|sonnet-5-5|fable-5-[12])$',
  ).hasMatch(model);

  Map<String, String> get _headers => {
    'content-type': 'application/json',
    'x-api-key': apiKey,
    'anthropic-version': apiVersion,
    // Required when the app runs on Flutter Web.
    'anthropic-dangerous-direct-browser-access': 'true',
    if (_fallbacks) 'anthropic-beta': _fallbackBeta,
  };

  Map<String, Object?> buildBody(LlmRequest request) => {
    'model': model,
    'max_tokens': request.maxTokens,
    'stream': true,
    if (request.system != null && request.system!.isNotEmpty)
      'system': request.system,
    'messages': [
      for (final m in request.messages)
        if (_content(m).isNotEmpty) {'role': m.role.name, 'content': _content(m)},
    ],
    if (request.tools.isNotEmpty)
      'tools': [
        for (final t in request.tools)
          {
            'name': t.name,
            'description': t.description,
            'input_schema': t.parameters,
            'eager_input_streaming': true,
          },
      ],
    if (_modern) 'thinking': {'type': 'adaptive', 'display': 'summarized'},
    if (_modern && request.effort != null)
      'output_config': {'effort': request.effort!.name},
    if (_fallbacks) 'fallbacks': 'default',
  };

  List<Map<String, Object?>> _content(Message m) => [
    for (final b in m.blocks)
      switch (b) {
        TextBlock(:final text) when text.trim().isNotEmpty => {
          'type': 'text',
          'text': text,
        },
        TextBlock() => null,
        ToolUseBlock() => b.toJson(),
        ToolResultBlock() => b.toJson(),
        OpaqueBlock(:final raw, :final provider) =>
          provider == providerId ? raw : null,
      },
  ].nonNulls.toList();

  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    final req = http.Request('POST', Uri.parse('$baseUrl/v1/messages'))
      ..headers.addAll(_headers)
      ..body = jsonEncode(buildBody(request));

    final res = await _http.send(req);
    if (res.statusCode != 200) {
      final body = await res.stream.bytesToString();
      throw LlmException(_errorMessage(body, res.statusCode), status: res.statusCode);
    }
    yield* parseStream(decodeSse(res.stream));
  }

  /// Folds Anthropic SSE events into [LlmEvent]s. Public for testing.
  Stream<LlmEvent> parseStream(Stream<SseEvent> events) async* {
    final blocks = <int, _Partial>{};
    var usage = const Usage();
    var stop = StopReason.other;

    await for (final e in events) {
      final Map<String, Object?> data;
      try {
        data = (jsonDecode(e.data) as Map).cast<String, Object?>();
      } on FormatException {
        continue;
      }

      switch (data['type']) {
        case 'message_start':
          final u = _map(_map(data['message'])['usage']);
          usage = Usage(
            input: _int(u['input_tokens']),
            cached: _int(u['cache_read_input_tokens']),
            output: _int(u['output_tokens']),
          );
        case 'content_block_start':
          final index = _int(data['index']);
          final block = _map(data['content_block']);
          final partial = _Partial(block);
          blocks[index] = partial;
          if (block['type'] == 'tool_use') {
            yield ToolCallStarted('${block['id']}', '${block['name']}');
          }
        case 'content_block_delta':
          final partial = blocks[_int(data['index'])];
          final delta = _map(data['delta']);
          if (partial == null) break;
          switch (delta['type']) {
            case 'text_delta':
              final text = '${delta['text'] ?? ''}';
              partial.text.write(text);
              yield TextDelta(text);
            case 'input_json_delta':
              partial.json.write(delta['partial_json'] ?? '');
            case 'thinking_delta':
              final text = '${delta['thinking'] ?? ''}';
              partial.text.write(text);
              yield ThinkingDelta(text);
            case 'signature_delta':
              partial.signature = '${delta['signature'] ?? ''}';
          }
        case 'message_delta':
          final delta = _map(data['delta']);
          stop = switch (delta['stop_reason']) {
            'end_turn' || 'stop_sequence' => StopReason.endTurn,
            'tool_use' => StopReason.toolUse,
            'max_tokens' => StopReason.maxTokens,
            'refusal' => StopReason.refusal,
            _ => stop,
          };
          final u = _map(data['usage']);
          if (u.isNotEmpty) {
            usage = Usage(
              input: usage.input,
              cached: usage.cached,
              output: _int(u['output_tokens']),
            );
          }
        case 'error':
          final err = _map(data['error']);
          throw LlmException('${err['message'] ?? 'Stream error'}');
      }
    }

    final ordered = blocks.keys.toList()..sort();
    final message = Message(Role.assistant, [
      for (final i in ordered) blocks[i]!.finish(),
    ]);
    yield TurnComplete(message, stop, usage);
  }

  /// Lists models available to this key.
  Future<List<String>> listModels() async {
    final res = await _http.get(
      Uri.parse('$baseUrl/v1/models?limit=100'),
      headers: _headers,
    );
    if (res.statusCode != 200) {
      throw LlmException(_errorMessage(res.body, res.statusCode), status: res.statusCode);
    }
    final data = _map(jsonDecode(res.body))['data'];
    return [for (final m in (data as List? ?? const [])) '${_map(m)['id']}'];
  }

  static String _errorMessage(String body, int status) {
    try {
      final err = _map(_map(jsonDecode(body))['error']);
      final msg = err['message'];
      if (msg != null) return 'Claude: $msg';
    } on FormatException {
      // fall through
    }
    return 'Claude request failed (HTTP $status)';
  }
}

class _Partial {
  _Partial(this.start);

  final Map<String, Object?> start;
  final text = StringBuffer();
  final json = StringBuffer();
  String? signature;

  Block finish() {
    switch (start['type']) {
      case 'text':
        return TextBlock(text.toString());
      case 'tool_use':
        final raw = json.toString();
        Map<String, Object?> input;
        if (raw.trim().isEmpty) {
          input = const {};
        } else {
          try {
            input = _map(jsonDecode(raw));
          } on FormatException {
            // Eager input streaming can end mid-JSON; the agent turns this
            // into an error tool result so the model can retry.
            input = {invalidJsonKey: raw};
          }
        }
        return ToolUseBlock(id: '${start['id']}', name: '${start['name']}', input: input);
      case 'thinking':
        return OpaqueBlock({
          'type': 'thinking',
          'thinking': text.toString(),
          'signature': signature ?? start['signature'] ?? '',
        });
      default:
        // redacted_thinking and anything newer: replay exactly as received.
        return OpaqueBlock(start);
    }
  }
}

/// Marker key placed in a tool input whose streamed JSON could not be parsed.
const invalidJsonKey = '__invalid_json__';

Map<String, Object?> _map(Object? v) =>
    v is Map ? v.cast<String, Object?>() : const {};

int _int(Object? v) => v is num ? v.toInt() : 0;
