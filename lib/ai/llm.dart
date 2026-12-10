/// Provider-neutral model of a tool-using chat conversation.
///
/// Every provider adapter translates to and from these types, so the agent
/// loop, UI and persistence never depend on a specific vendor's wire format.
library;

import 'dart:async';

enum Role { user, assistant }

sealed class Block {
  const Block();

  Map<String, Object?> toJson();

  static Block fromJson(Map<String, Object?> json) => switch (json['type']) {
    'text' => TextBlock(json['text'] as String? ?? ''),
    'tool_use' => ToolUseBlock(
      id: json['id'] as String,
      name: json['name'] as String,
      input: (json['input'] as Map?)?.cast<String, Object?>() ?? const {},
    ),
    'tool_result' => ToolResultBlock(
      toolUseId: json['tool_use_id'] as String,
      content: json['content'] as String? ?? '',
      isError: json['is_error'] as bool? ?? false,
    ),
    _ => OpaqueBlock(json),
  };
}

class TextBlock extends Block {
  const TextBlock(this.text);

  final String text;

  @override
  Map<String, Object?> toJson() => {'type': 'text', 'text': text};
}

class ToolUseBlock extends Block {
  const ToolUseBlock({required this.id, required this.name, required this.input});

  final String id;
  final String name;
  final Map<String, Object?> input;

  @override
  Map<String, Object?> toJson() => {
    'type': 'tool_use',
    'id': id,
    'name': name,
    'input': input,
  };
}

class ToolResultBlock extends Block {
  const ToolResultBlock({
    required this.toolUseId,
    required this.content,
    this.isError = false,
  });

  final String toolUseId;
  final String content;
  final bool isError;

  @override
  Map<String, Object?> toJson() => {
    'type': 'tool_result',
    'tool_use_id': toolUseId,
    'content': content,
    if (isError) 'is_error': true,
  };
}

/// A provider-specific block (e.g. Anthropic `thinking`) that must be sent
/// back verbatim to the provider that produced it and dropped for others.
class OpaqueBlock extends Block {
  const OpaqueBlock(this.raw, {this.provider = 'anthropic'});

  final Map<String, Object?> raw;
  final String provider;

  @override
  Map<String, Object?> toJson() => raw;
}

class Message {
  const Message(this.role, this.blocks);

  Message.user(String text) : this(Role.user, [TextBlock(text)]);
  Message.assistant(String text) : this(Role.assistant, [TextBlock(text)]);

  final Role role;
  final List<Block> blocks;

  String get text =>
      blocks.whereType<TextBlock>().map((b) => b.text).join().trim();

  List<ToolUseBlock> get toolUses => blocks.whereType<ToolUseBlock>().toList();

  Map<String, Object?> toJson() => {
    'role': role.name,
    'blocks': [for (final b in blocks) b.toJson()],
  };

  factory Message.fromJson(Map<String, Object?> json) => Message(
    Role.values.byName(json['role'] as String),
    [
      for (final b in (json['blocks'] as List? ?? const []))
        Block.fromJson((b as Map).cast<String, Object?>()),
    ],
  );
}

/// A function the model may call.
class ToolSpec {
  const ToolSpec({
    required this.name,
    required this.description,
    required this.parameters,
  });

  final String name;
  final String description;

  /// JSON Schema object describing the input.
  final Map<String, Object?> parameters;
}

enum Effort { low, medium, high, xhigh, max }

class LlmRequest {
  const LlmRequest({
    required this.messages,
    this.system,
    this.tools = const [],
    this.maxTokens = 32000,
    this.effort,
  });

  final String? system;
  final List<Message> messages;
  final List<ToolSpec> tools;
  final int maxTokens;

  /// Reasoning depth, where the provider supports it.
  final Effort? effort;
}

enum StopReason { endTurn, toolUse, maxTokens, refusal, other }

class Usage {
  const Usage({this.input = 0, this.output = 0, this.cached = 0});

  final int input;
  final int output;
  final int cached;

  Usage operator +(Usage o) =>
      Usage(input: input + o.input, output: output + o.output, cached: cached + o.cached);
}

/// Incremental events streamed from a model.
sealed class LlmEvent {
  const LlmEvent();
}

class TextDelta extends LlmEvent {
  const TextDelta(this.text);
  final String text;
}

/// The model began calling a tool; input is still streaming.
class ToolCallStarted extends LlmEvent {
  const ToolCallStarted(this.id, this.name);
  final String id;
  final String name;
}

/// Reasoning is happening (summary text may be empty).
class ThinkingDelta extends LlmEvent {
  const ThinkingDelta(this.text);
  final String text;
}

/// The turn is complete.
class TurnComplete extends LlmEvent {
  const TurnComplete(this.message, this.stopReason, this.usage);
  final Message message;
  final StopReason stopReason;
  final Usage usage;
}

/// A chat model endpoint.
abstract interface class LlmClient {
  /// Stable provider id (`anthropic`, `openai`, …).
  String get providerId;

  String get model;

  /// Streams one assistant turn. The stream always ends with [TurnComplete]
  /// or an error.
  Stream<LlmEvent> stream(LlmRequest request);
}

extension LlmClientX on LlmClient {
  /// Runs a turn to completion and returns the final message.
  Future<TurnComplete> complete(LlmRequest request) async {
    TurnComplete? done;
    await for (final event in stream(request)) {
      if (event is TurnComplete) done = event;
    }
    if (done == null) throw StateError('Model stream ended without a result.');
    return done;
  }

  /// Convenience for one-shot prompts with no tools.
  Future<String> ask(String prompt, {String? system, int maxTokens = 8000}) async {
    final done = await complete(
      LlmRequest(
        system: system,
        messages: [Message.user(prompt)],
        maxTokens: maxTokens,
        effort: Effort.low,
      ),
    );
    return done.message.text;
  }
}

class LlmException implements Exception {
  const LlmException(this.message, {this.status});
  final String message;
  final int? status;

  @override
  String toString() => message;
}
