import 'dart:async';

import '../llm.dart';
import '../providers/anthropic.dart' show invalidJsonKey;
import 'tool.dart';

/// Things that happen during an agent run, streamed to the UI.
sealed class AgentEvent {
  const AgentEvent();
}

class AgentText extends AgentEvent {
  const AgentText(this.delta);
  final String delta;
}

class AgentThinking extends AgentEvent {
  const AgentThinking(this.delta);
  final String delta;
}

class AgentToolStarted extends AgentEvent {
  const AgentToolStarted(this.call, this.label, this.risk);
  final ToolUseBlock call;
  final String label;
  final ToolRisk risk;
}

class AgentToolFinished extends AgentEvent {
  const AgentToolFinished(this.call, this.output, this.elapsed);
  final ToolUseBlock call;
  final ToolOutput output;
  final Duration elapsed;
}

/// A message to append to the conversation history (assistant turns and
/// tool-result turns), in order.
class AgentMessage extends AgentEvent {
  const AgentMessage(this.message);
  final Message message;
}

class AgentDone extends AgentEvent {
  const AgentDone(this.stopReason, this.usage, this.steps);
  final StopReason stopReason;
  final Usage usage;
  final int steps;
}

/// Asked before any [ToolRisk.live] tool runs. Return true to allow.
typedef ApprovalHandler = Future<bool> Function(ToolUseBlock call, AgentTool tool, String label);

/// A manual tool-use loop: stream a turn, run the requested tools, feed the
/// results back, repeat until the model ends its turn.
class Agent {
  Agent({
    required this.llm,
    required this.system,
    required List<AgentTool> tools,
    this.approve,
    this.maxSteps = 40,
    this.maxTokens = 32000,
    this.effort,
  }) : tools = {for (final t in tools) t.name: t};

  final LlmClient llm;
  final String system;
  final Map<String, AgentTool> tools;
  final ApprovalHandler? approve;
  final int maxSteps;
  final int maxTokens;
  final Effort? effort;

  bool _cancelled = false;

  /// Stops the run after the current step.
  void cancel() => _cancelled = true;

  bool get isCancelled => _cancelled;

  /// Runs from [history] (which should end with the new user message).
  Stream<AgentEvent> run(List<Message> history) async* {
    final messages = [...history];
    var usage = const Usage();
    var steps = 0;

    while (true) {
      if (_cancelled) {
        yield AgentDone(StopReason.other, usage, steps);
        return;
      }
      steps++;

      TurnComplete? turn;
      await for (final event in llm.stream(
        LlmRequest(
          system: system,
          messages: List.unmodifiable(messages),
          tools: [for (final t in tools.values) t.spec],
          maxTokens: maxTokens,
          effort: effort,
        ),
      )) {
        switch (event) {
          case TextDelta(:final text):
            yield AgentText(text);
          case ThinkingDelta(:final text):
            yield AgentThinking(text);
          case ToolCallStarted():
            break;
          case TurnComplete():
            turn = event;
        }
        if (_cancelled) break;
      }
      if (turn == null) {
        yield AgentDone(StopReason.other, usage, steps);
        return;
      }

      usage = usage + turn.usage;
      messages.add(turn.message);
      yield AgentMessage(turn.message);

      final calls = turn.message.toolUses;
      // Never run tool calls from a truncated or refused turn.
      if (turn.stopReason != StopReason.toolUse || calls.isEmpty || _cancelled) {
        yield AgentDone(turn.stopReason, usage, steps);
        return;
      }

      final results = await _runTools(calls).toList();
      final blocks = <Block>[];
      for (final e in results) {
        yield e;
        if (e is AgentToolFinished) {
          blocks.add(ToolResultBlock(
            toolUseId: e.call.id,
            content: e.output.content,
            isError: e.output.isError,
          ));
        }
      }

      if (steps >= maxSteps) {
        blocks.add(TextBlock(
          'You have reached the step limit for this run. Stop calling tools '
          'and summarise what you did and what remains.',
        ));
      }
      final resultMessage = Message(Role.user, blocks);
      messages.add(resultMessage);
      yield AgentMessage(resultMessage);

      if (steps > maxSteps) {
        yield AgentDone(StopReason.maxTokens, usage, steps);
        return;
      }
    }
  }

  /// Runs read-only calls concurrently and everything else in order, yielding
  /// start/finish events. Finish events come out in the original call order.
  Stream<AgentEvent> _runTools(List<ToolUseBlock> calls) async* {
    final pending = <int, Future<AgentToolFinished>>{};
    for (var i = 0; i < calls.length; i++) {
      final call = calls[i];
      final tool = tools[call.name];
      final label = tool?.label(call.input) ?? call.name;
      final risk = _riskOf(tool, call);
      yield AgentToolStarted(call, label, risk);
      if (tool == null || risk == ToolRisk.read) {
        pending[i] = _execute(call, tool, label);
      } else {
        // Let earlier reads settle before a side-effecting call, so actions
        // happen in the order the model asked for them.
        await Future.wait(pending.values);
        pending[i] = Future.value(await _execute(call, tool, label));
      }
    }
    for (var i = 0; i < calls.length; i++) {
      yield await pending[i]!;
    }
  }

  static ToolRisk _riskOf(AgentTool? tool, ToolUseBlock call) {
    if (tool == null) return ToolRisk.read;
    try {
      return tool.riskFor(call.input);
    } on Object {
      return tool.risk;
    }
  }

  Future<AgentToolFinished> _execute(ToolUseBlock call, AgentTool? tool, String label) async {
    final watch = Stopwatch()..start();
    ToolOutput output;
    if (tool == null) {
      output = ToolOutput.error('Unknown tool "${call.name}". Available: ${tools.keys.join(', ')}.');
    } else if (call.input.containsKey(invalidJsonKey)) {
      output = const ToolOutput.error(
        'INVALID_JSON: your tool input was cut off or malformed. Call the tool again with complete, valid JSON.',
      );
    } else if (_riskOf(tool, call) == ToolRisk.live &&
        approve != null &&
        !await approve!(call, tool, label)) {
      output = const ToolOutput.error('The user declined this action. Do not retry it; ask how they want to proceed.');
    } else {
      try {
        output = await tool.run(call.input);
      } on ToolInputError catch (e) {
        output = ToolOutput.error(e.message);
      } catch (e) {
        output = ToolOutput.error('$e');
      }
    }
    return AgentToolFinished(call, _clip(output), watch.elapsed);
  }

  /// Keeps tool results within a sane size for the context window.
  static ToolOutput _clip(ToolOutput o) {
    const limit = 60000;
    if (o.content.length <= limit) return o;
    return ToolOutput(
      '${o.content.substring(0, limit)}\n\n[truncated ${o.content.length - limit} characters]',
      isError: o.isError,
    );
  }
}
