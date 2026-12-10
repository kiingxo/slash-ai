import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:slash/ai/agent/agent.dart';
import 'package:slash/ai/agent/tool.dart';
import 'package:slash/ai/llm.dart';
import 'package:slash/ai/providers/anthropic.dart';
import 'package:slash/ai/providers/openai_compat.dart';
import 'package:slash/core/net/sse.dart';

Stream<SseEvent> sse(List<Map<String, Object?>> events) =>
    Stream.fromIterable([for (final e in events) SseEvent(event: '${e['type']}', data: jsonEncode(e))]);

/// Scripted model: each call to [stream] plays the next turn.
class FakeLlm implements LlmClient {
  FakeLlm(this.turns);

  final List<TurnComplete> turns;
  final requests = <LlmRequest>[];

  @override
  String get providerId => 'fake';
  @override
  String get model => 'fake-1';

  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    requests.add(request);
    final turn = turns.removeAt(0);
    final text = turn.message.text;
    if (text.isNotEmpty) yield TextDelta(text);
    yield turn;
  }
}

class EchoTool extends AgentTool {
  EchoTool({this.risk = ToolRisk.read, this.name = 'echo'});

  @override
  final String name;
  @override
  final ToolRisk risk;
  final calls = <Map<String, Object?>>[];

  @override
  String get description => 'echo';
  @override
  Map<String, Object?> get parameters => schema({'text': str('text')});

  @override
  Future<ToolOutput> run(Map<String, Object?> input) async {
    calls.add(input);
    return ToolOutput('echo: ${input['text']}');
  }
}

TurnComplete toolTurn(List<ToolUseBlock> calls) =>
    TurnComplete(Message(Role.assistant, calls), StopReason.toolUse, const Usage(input: 10, output: 5));

TurnComplete endTurn(String text) =>
    TurnComplete(Message.assistant(text), StopReason.endTurn, const Usage(input: 20, output: 7));

void main() {
  group('AnthropicClient.parseStream', () {
    final client = AnthropicClient(apiKey: 'k', model: 'claude-opus-5-5');

    test('assembles text, thinking and streamed tool input', () async {
      final events = await client.parseStream(sse([
        {'type': 'message_start', 'message': {'usage': {'input_tokens': 42, 'cache_read_input_tokens': 7}}},
        {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'thinking', 'thinking': ''}},
        {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'thinking_delta', 'thinking': 'hmm'}},
        {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'signature_delta', 'signature': 'sig'}},
        {'type': 'content_block_stop', 'index': 0},
        {'type': 'content_block_start', 'index': 1, 'content_block': {'type': 'text', 'text': ''}},
        {'type': 'content_block_delta', 'index': 1, 'delta': {'type': 'text_delta', 'text': 'Let me '}},
        {'type': 'content_block_delta', 'index': 1, 'delta': {'type': 'text_delta', 'text': 'look.'}},
        {'type': 'content_block_start', 'index': 2, 'content_block': {'type': 'tool_use', 'id': 'tu_1', 'name': 'read_file', 'input': {}}},
        {'type': 'content_block_delta', 'index': 2, 'delta': {'type': 'input_json_delta', 'partial_json': '{"path": "lib/'}},
        {'type': 'content_block_delta', 'index': 2, 'delta': {'type': 'input_json_delta', 'partial_json': 'main.dart"}'}},
        {'type': 'message_delta', 'delta': {'stop_reason': 'tool_use'}, 'usage': {'output_tokens': 99}},
        {'type': 'message_stop'},
      ])).toList();

      expect(events.whereType<TextDelta>().map((e) => e.text).join(), 'Let me look.');
      expect(events.whereType<ThinkingDelta>().single.text, 'hmm');
      expect(events.whereType<ToolCallStarted>().single.name, 'read_file');

      final done = events.last as TurnComplete;
      expect(done.stopReason, StopReason.toolUse);
      expect(done.usage.input, 42);
      expect(done.usage.cached, 7);
      expect(done.usage.output, 99);

      final blocks = done.message.blocks;
      expect(blocks[0], isA<OpaqueBlock>());
      expect((blocks[0] as OpaqueBlock).raw, {'type': 'thinking', 'thinking': 'hmm', 'signature': 'sig'});
      expect((blocks[1] as TextBlock).text, 'Let me look.');
      final call = blocks[2] as ToolUseBlock;
      expect(call.id, 'tu_1');
      expect(call.input, {'path': 'lib/main.dart'});
    });

    test('marks truncated tool JSON instead of throwing', () async {
      final events = await client.parseStream(sse([
        {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'tool_use', 'id': 't', 'name': 'write_file'}},
        {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'input_json_delta', 'partial_json': '{"path": "a", "content": "unterm'}},
        {'type': 'message_delta', 'delta': {'stop_reason': 'max_tokens'}},
      ])).toList();
      final done = events.last as TurnComplete;
      expect(done.stopReason, StopReason.maxTokens);
      expect(done.message.toolUses.single.input.containsKey(invalidJsonKey), isTrue);
    });

    test('surfaces stream errors', () {
      expect(
        client.parseStream(sse([
          {'type': 'error', 'error': {'type': 'overloaded_error', 'message': 'Overloaded'}},
        ])).toList(),
        throwsA(isA<LlmException>().having((e) => e.message, 'message', 'Overloaded')),
      );
    });

    test('request body: tools, adaptive thinking, effort, fallbacks, replay rules', () {
      final body = client.buildBody(LlmRequest(
        system: 'sys',
        effort: Effort.high,
        tools: const [ToolSpec(name: 't', description: 'd', parameters: {'type': 'object'})],
        messages: [
          Message.user('hi'),
          const Message(Role.assistant, [
            OpaqueBlock({'type': 'thinking', 'thinking': '', 'signature': 's'}),
            OpaqueBlock({'type': 'x'}, provider: 'openai'),
            TextBlock(''),
            ToolUseBlock(id: '1', name: 't', input: {}),
          ]),
          const Message(Role.user, [ToolResultBlock(toolUseId: '1', content: 'ok')]),
        ],
      ));
      expect(body['system'], 'sys');
      expect(body['thinking'], {'type': 'adaptive', 'display': 'summarized'});
      expect(body['output_config'], {'effort': 'high'});
      expect(body['fallbacks'], 'default');
      expect((body['tools'] as List).single, containsPair('eager_input_streaming', true));
      final assistant = (body['messages'] as List)[1] as Map;
      final content = assistant['content'] as List;
      // Own thinking kept, other provider's block and empty text dropped.
      expect(content.map((b) => (b as Map)['type']), ['thinking', 'tool_use']);
      expect(body.containsKey('temperature'), isFalse);
    });

    test('older models get no thinking/effort fields', () {
      final old = AnthropicClient(apiKey: 'k', model: 'claude-3-5-haiku-latest');
      final body = old.buildBody(LlmRequest(messages: [Message.user('x')], effort: Effort.low));
      expect(body.containsKey('thinking'), isFalse);
      expect(body.containsKey('output_config'), isFalse);
      expect(body.containsKey('fallbacks'), isFalse);
    });

    test('sends version and auth headers over HTTP', () async {
      late http.BaseRequest seen;
      final mock = MockClient.streaming((req, _) async {
        seen = req;
        final body = [
          'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
          'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}\n\n',
          'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}\n\n',
        ];
        return http.StreamedResponse(Stream.fromIterable(body.map(utf8.encode)), 200);
      });
      final c = AnthropicClient(apiKey: 'secret', model: 'claude-opus-5-5', httpClient: mock);
      final text = await c.ask('hello');
      expect(text, 'ok');
      expect(seen.headers['x-api-key'], 'secret');
      expect(seen.headers['anthropic-version'], AnthropicClient.apiVersion);
      expect(seen.url.toString(), 'https://api.anthropic.com/v1/messages');
    });

    test('maps HTTP errors to LlmException', () async {
      final mock = MockClient((_) async => http.Response('{"error":{"message":"invalid x-api-key"}}', 401));
      final c = AnthropicClient(apiKey: 'bad', model: 'claude-opus-5-5', httpClient: mock);
      expect(
        () => c.ask('hi'),
        throwsA(isA<LlmException>().having((e) => e.status, 'status', 401)),
      );
    });
  });

  group('OpenAiCompatClient', () {
    final client = OpenAiCompatClient(providerId: 'openrouter', baseUrl: 'https://x/v1', model: 'm', apiKey: 'k');

    test('parses deltas, tool calls and usage', () async {
      Map<String, Object?> chunk(Map<String, Object?> delta, {String? finish}) => {
        'choices': [
          {'delta': delta, 'finish_reason': finish},
        ],
      };
      final events = await client.parseStream(Stream.fromIterable([
        SseEvent(data: jsonEncode(chunk({'content': 'Hi '}))),
        SseEvent(data: jsonEncode(chunk({'content': 'there'}))),
        SseEvent(data: jsonEncode(chunk({
          'tool_calls': [
            {'index': 0, 'id': 'call_a', 'function': {'name': 'echo', 'arguments': '{"te'}},
          ],
        }))),
        SseEvent(data: jsonEncode(chunk({
          'tool_calls': [
            {'index': 0, 'function': {'arguments': 'xt":"x"}'}},
          ],
        }, finish: 'tool_calls'))),
        SseEvent(data: jsonEncode({'choices': <Object>[], 'usage': {'prompt_tokens': 3, 'completion_tokens': 4}})),
        const SseEvent(data: '[DONE]'),
      ])).toList();

      final done = events.last as TurnComplete;
      expect(done.message.text, 'Hi there');
      expect(done.stopReason, StopReason.toolUse);
      expect(done.message.toolUses.single.input, {'text': 'x'});
      expect(done.message.toolUses.single.id, 'call_a');
      expect(done.usage.output, 4);
    });

    test('serialises tool results as tool messages', () {
      final body = client.buildBody(LlmRequest(
        system: 'sys',
        messages: [
          Message.user('go'),
          const Message(Role.assistant, [ToolUseBlock(id: 'c1', name: 'echo', input: {'text': 'a'})]),
          const Message(Role.user, [ToolResultBlock(toolUseId: 'c1', content: 'done')]),
        ],
      ));
      final messages = (body['messages'] as List).cast<Map<String, Object?>>();
      expect(messages.map((m) => m['role']), ['system', 'user', 'assistant', 'tool']);
      expect(messages[3]['tool_call_id'], 'c1');
      final call = (messages[2]['tool_calls'] as List).single as Map;
      expect(jsonDecode('${(call['function'] as Map)['arguments']}'), {'text': 'a'});
      expect(body['max_tokens'], isNotNull);
    });
  });

  group('Agent', () {
    test('runs tools and feeds results back until end_turn', () async {
      final tool = EchoTool();
      final llm = FakeLlm([
        toolTurn(const [
          ToolUseBlock(id: 'a', name: 'echo', input: {'text': '1'}),
          ToolUseBlock(id: 'b', name: 'echo', input: {'text': '2'}),
        ]),
        endTurn('All done.'),
      ]);
      final agent = Agent(llm: llm, system: 's', tools: [tool]);
      final events = await agent.run([Message.user('go')]).toList();

      expect(tool.calls, hasLength(2));
      final done = events.last as AgentDone;
      expect(done.stopReason, StopReason.endTurn);
      expect(done.usage.input, 30);
      expect(done.steps, 2);

      // Both results travel back in ONE user message, in call order.
      final second = llm.requests[1].messages;
      final results = second.last.blocks.cast<ToolResultBlock>();
      expect(results.map((r) => r.toolUseId), ['a', 'b']);
      expect(results.first.content, 'echo: 1');
    });

    test('unknown tools and invalid JSON become error results', () async {
      final llm = FakeLlm([
        toolTurn(const [
          ToolUseBlock(id: 'a', name: 'nope', input: {}),
          ToolUseBlock(id: 'b', name: 'echo', input: {invalidJsonKey: '{'}),
        ]),
        endTurn('ok'),
      ]);
      final events = await Agent(llm: llm, system: 's', tools: [EchoTool()]).run([Message.user('x')]).toList();
      final finished = events.whereType<AgentToolFinished>().toList();
      expect(finished.every((f) => f.output.isError), isTrue);
      expect(finished[1].output.content, startsWith('INVALID_JSON'));
    });

    test('live tools require approval; declines are reported to the model', () async {
      final live = EchoTool(risk: ToolRisk.live, name: 'ssh');
      final llm = FakeLlm([
        toolTurn(const [ToolUseBlock(id: 'a', name: 'ssh', input: {'text': 'rm'})]),
        endTurn('ok'),
      ]);
      final asked = <String>[];
      final agent = Agent(
        llm: llm,
        system: 's',
        tools: [live],
        approve: (call, tool, label) async {
          asked.add(call.name);
          return false;
        },
      );
      final events = await agent.run([Message.user('x')]).toList();
      expect(asked, ['ssh']);
      expect(live.calls, isEmpty);
      expect(events.whereType<AgentToolFinished>().single.output.content, contains('declined'));
    });

    test('does not run tools from a truncated turn', () async {
      final tool = EchoTool();
      final llm = FakeLlm([
        TurnComplete(
          const Message(Role.assistant, [ToolUseBlock(id: 'a', name: 'echo', input: {})]),
          StopReason.maxTokens,
          const Usage(),
        ),
      ]);
      final events = await Agent(llm: llm, system: 's', tools: [tool]).run([Message.user('x')]).toList();
      expect(tool.calls, isEmpty);
      expect((events.last as AgentDone).stopReason, StopReason.maxTokens);
    });

    test('step limit forces a wrap-up', () async {
      final llm = FakeLlm([
        for (var i = 0; i < 5; i++) toolTurn([ToolUseBlock(id: '$i', name: 'echo', input: const {})]),
      ]);
      final events = await Agent(llm: llm, system: 's', tools: [EchoTool()], maxSteps: 2).run([Message.user('x')]).toList();
      expect(events.last, isA<AgentDone>());
      expect(llm.requests.length, 3);
      final note = llm.requests[2].messages.last.blocks.whereType<TextBlock>().single.text;
      expect(note, contains('step limit'));
    });
  });

  test('Message JSON round-trips', () {
    const m = Message(Role.assistant, [
      TextBlock('hi'),
      ToolUseBlock(id: '1', name: 'x', input: {'a': 1}),
      OpaqueBlock({'type': 'thinking', 'thinking': 't', 'signature': 's'}),
    ]);
    final back = Message.fromJson(jsonDecode(jsonEncode(m.toJson())) as Map<String, Object?>);
    expect(back.text, 'hi');
    expect(back.toolUses.single.input, {'a': 1});
    expect((back.blocks[2] as OpaqueBlock).raw['signature'], 's');
  });
}
