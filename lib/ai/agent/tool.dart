import '../llm.dart';

/// How much a tool can affect the outside world.
enum ToolRisk {
  /// Reads only. Runs without asking.
  read,

  /// Changes local, reviewable state (e.g. staged file edits). Runs freely —
  /// nothing leaves the device until the user ships it.
  stage,

  /// Touches a live system (SSH command, GitHub comment). Needs approval.
  live,
}

class ToolOutput {
  const ToolOutput(this.content, {this.isError = false});

  const ToolOutput.error(this.content) : isError = true;

  final String content;
  final bool isError;
}

/// A capability the agent can invoke.
abstract class AgentTool {
  const AgentTool();

  String get name;
  String get description;
  Map<String, Object?> get parameters;
  ToolRisk get risk => ToolRisk.read;

  /// Risk of one call. Defaults to [risk]; tools whose danger depends on
  /// the input (a shell command, a write to a server) override this.
  ToolRisk riskFor(Map<String, Object?> input) => risk;

  /// Short human label for the activity feed, e.g. "Read lib/main.dart".
  String label(Map<String, Object?> input) => name;

  Future<ToolOutput> run(Map<String, Object?> input);

  ToolSpec get spec => ToolSpec(name: name, description: description, parameters: parameters);
}

/// JSON-schema helpers to keep tool definitions short.
Map<String, Object?> schema(
  Map<String, Map<String, Object?>> properties, {
  List<String> required = const [],
}) => {
  'type': 'object',
  'properties': properties,
  'required': required,
  'additionalProperties': false,
};

Map<String, Object?> str(String description, {List<String>? oneOf}) => {
  'type': 'string',
  'description': description,
  'enum': ?oneOf,
};

Map<String, Object?> integer(String description) => {
  'type': 'integer',
  'description': description,
};

/// Input accessors that fail with messages the model can act on.
extension ToolInput on Map<String, Object?> {
  String need(String key) {
    final v = this[key];
    if (v is String && v.isNotEmpty) return v;
    throw ToolInputError('Missing required string "$key".');
  }

  String? opt(String key) {
    final v = this[key];
    return v is String && v.isNotEmpty ? v : null;
  }

  int? optInt(String key) {
    final v = this[key];
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  int needInt(String key) =>
      optInt(key) ?? (throw ToolInputError('Missing required integer "$key".'));
}

class ToolInputError implements Exception {
  const ToolInputError(this.message);
  final String message;

  @override
  String toString() => message;
}
