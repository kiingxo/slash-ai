import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/net/sse.dart';
import '../llm.dart';
import 'anthropic.dart' show invalidJsonKey;

/// Any endpoint speaking the OpenAI Chat Completions protocol: OpenAI,
/// OpenRouter, Gemini's compatibility layer, Groq, Ollama, LM Studio…
class OpenAiCompatClient implements LlmClient {
  OpenAiCompatClient({
    required this.providerId,
    required this.baseUrl,
    required this.model,
    this.apiKey,
    this.extraHeaders = const {},
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  @override
  final String providerId;
  @override
  final String model;
  final String baseUrl;
  final String? apiKey;
  final Map<String, String> extraHeaders;
  final http.Client _http;

  String get _root => baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl;

  Map<String, String> get _headers => {
    'content-type': 'application/json',
    if (apiKey != null && apiKey!.isNotEmpty) 'authorization': 'Bearer $apiKey',
    ...extraHeaders,
  };

  bool get _isOpenAi => providerId == 'openai';

  bool get _reasoningModel =>
      RegExp(r'^(o\d|gpt-5)').hasMatch(model.split('/').last);

  Map<String, Object?> buildBody(LlmRequest request) {
    final messages = <Map<String, Object?>>[
      if (request.system != null && request.system!.isNotEmpty)
        {'role': _isOpenAi ? 'developer' : 'system', 'content': request.system},
    ];

    for (final m in request.messages) {
      if (m.role == Role.assistant) {
        final calls = m.toolUses;
        messages.add({
          'role': 'assistant',
          'content': m.text.isEmpty ? null : m.text,
          if (calls.isNotEmpty)
            'tool_calls': [
              for (final c in calls)
                {
                  'id': c.id,
                  'type': 'function',
                  'function': {'name': c.name, 'arguments': jsonEncode(c.input)},
                },
            ],
        });
        continue;
      }
      // User turns: tool results become `tool` messages, text stays user.
      for (final b in m.blocks.whereType<ToolResultBlock>()) {
        messages.add({
          'role': 'tool',
          'tool_call_id': b.toolUseId,
          'content': b.isError ? 'ERROR: ${b.content}' : b.content,
        });
      }
      final text = m.text;
      if (text.isNotEmpty) messages.add({'role': 'user', 'content': text});
    }

    final effort = request.effort;
    return {
      'model': model,
      'stream': true,
      'stream_options': {'include_usage': true},
      _isOpenAi ? 'max_completion_tokens' : 'max_tokens': request.maxTokens,
      'messages': messages,
      if (request.tools.isNotEmpty)
        'tools': [
          for (final t in request.tools)
            {
              'type': 'function',
              'function': {
                'name': t.name,
                'description': t.description,
                'parameters': t.parameters,
              },
            },
        ],
      if (effort != null && _reasoningModel)
        'reasoning_effort': switch (effort) {
          Effort.low => 'low',
          Effort.medium => 'medium',
          _ => 'high',
        },
    };
  }

  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    final req = http.Request('POST', Uri.parse('$_root/chat/completions'))
      ..headers.addAll(_headers)
      ..body = jsonEncode(buildBody(request));

    final res = await _http.send(req);
    if (res.statusCode != 200) {
      final body = await res.stream.bytesToString();
      throw LlmException(_errorMessage(body, res.statusCode), status: res.statusCode);
    }
    yield* parseStream(decodeSse(res.stream));
  }

  /// Folds Chat Completions chunks into [LlmEvent]s. Public for testing.
  Stream<LlmEvent> parseStream(Stream<SseEvent> events) async* {
    final text = StringBuffer();
    final calls = <int, _Call>{};
    var stop = StopReason.other;
    var usage = const Usage();

    await for (final e in events) {
      if (e.data.trim() == '[DONE]') break;
      final Map<String, Object?> chunk;
      try {
        chunk = (jsonDecode(e.data) as Map).cast<String, Object?>();
      } on FormatException {
        continue;
      }
      if (chunk['error'] != null) {
        throw LlmException('${_map(chunk['error'])['message'] ?? chunk['error']}');
      }

      final u = _map(chunk['usage']);
      if (u.isNotEmpty) {
        usage = Usage(
          input: _int(u['prompt_tokens']),
          output: _int(u['completion_tokens']),
          cached: _int(_map(u['prompt_tokens_details'])['cached_tokens']),
        );
      }

      final choices = chunk['choices'];
      if (choices is! List || choices.isEmpty) continue;
      final choice = _map(choices.first);
      final delta = _map(choice['delta']);

      final reasoning = delta['reasoning'] ?? delta['reasoning_content'];
      if (reasoning is String && reasoning.isNotEmpty) {
        yield ThinkingDelta(reasoning);
      }
      final content = delta['content'];
      if (content is String && content.isNotEmpty) {
        text.write(content);
        yield TextDelta(content);
      }
      final toolCalls = delta['tool_calls'];
      if (toolCalls is List) {
        for (final raw in toolCalls) {
          final tc = _map(raw);
          final index = _int(tc['index']);
          final fn = _map(tc['function']);
          final call = calls.putIfAbsent(index, _Call.new);
          if (tc['id'] is String) call.id = tc['id']! as String;
          if (fn['name'] is String && (fn['name']! as String).isNotEmpty) {
            final first = call.name.isEmpty;
            call.name = fn['name']! as String;
            if (first) yield ToolCallStarted(call.id, call.name);
          }
          if (fn['arguments'] is String) call.args.write(fn['arguments']);
        }
      }

      switch (choice['finish_reason']) {
        case 'stop':
          stop = StopReason.endTurn;
        case 'tool_calls' || 'function_call':
          stop = StopReason.toolUse;
        case 'length':
          stop = StopReason.maxTokens;
        case 'content_filter':
          stop = StopReason.refusal;
      }
    }

    final blocks = <Block>[
      if (text.isNotEmpty) TextBlock(text.toString()),
      for (final i in (calls.keys.toList()..sort())) calls[i]!.finish(i),
    ];
    if (calls.isNotEmpty && stop == StopReason.other) stop = StopReason.toolUse;
    yield TurnComplete(Message(Role.assistant, blocks), stop, usage);
  }

  /// Lists models from `GET /models`.
  Future<List<String>> listModels() async {
    final res = await _http.get(Uri.parse('$_root/models'), headers: _headers);
    if (res.statusCode != 200) {
      throw LlmException(_errorMessage(res.body, res.statusCode), status: res.statusCode);
    }
    final data = _map(jsonDecode(res.body))['data'];
    final ids = [for (final m in (data as List? ?? const [])) '${_map(m)['id']}'];
    return ids..sort();
  }

  String _errorMessage(String body, int status) {
    try {
      final json = jsonDecode(body);
      final err = json is List ? _map(json.firstOrNull)['error'] : _map(json)['error'];
      final msg = err is Map ? err['message'] : err;
      if (msg != null) return '$providerId: $msg';
    } on FormatException {
      // fall through
    }
    return '$providerId request failed (HTTP $status)';
  }
}

class _Call {
  String id = '';
  String name = '';
  final args = StringBuffer();

  ToolUseBlock finish(int index) {
    final raw = args.toString();
    Map<String, Object?> input;
    if (raw.trim().isEmpty) {
      input = const {};
    } else {
      try {
        input = _map(jsonDecode(raw));
      } on FormatException {
        input = {invalidJsonKey: raw};
      }
    }
    return ToolUseBlock(
      id: id.isEmpty ? 'call_$index' : id,
      name: name,
      input: input,
    );
  }
}

Map<String, Object?> _map(Object? v) =>
    v is Map ? v.cast<String, Object?>() : const {};

int _int(Object? v) => v is num ? v.toInt() : 0;
