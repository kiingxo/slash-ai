import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Everything a command needs to act.
class CommandContext {
  const CommandContext(this.context, this.ref, this.args);

  final BuildContext context;
  final WidgetRef ref;

  /// Text typed after the command name, trimmed.
  final String args;
}

/// A `/slash` command, runnable from the palette or the agent composer.
class SlashCommand {
  const SlashCommand({
    required this.name,
    required this.title,
    required this.icon,
    required this.run,
    this.hint,
    this.description = '',
    this.aliases = const [],
    this.group = 'General',
  });

  /// Without the leading slash, e.g. `fix`.
  final String name;
  final String title;
  final IconData icon;

  /// Shown after the name to describe arguments, e.g. `#issue`.
  final String? hint;
  final String description;
  final List<String> aliases;
  final String group;
  final Future<void> Function(CommandContext c) run;

  String get trigger => '/$name';

  /// Text the fuzzy matcher searches.
  String get searchText => '/$name ${aliases.map((a) => '/$a').join(' ')} $title';

  bool matches(String word) => word == name || aliases.contains(word);
}

/// Splits `/fix #12 please` into (`fix`, `#12 please`). Returns null when the
/// input isn't a command.
(String, String)? parseCommand(String input) {
  final text = input.trimLeft();
  if (!text.startsWith('/') || text.length < 2) return null;
  final space = text.indexOf(RegExp(r'\s'));
  final name = (space == -1 ? text.substring(1) : text.substring(1, space)).toLowerCase();
  final args = space == -1 ? '' : text.substring(space).trim();
  return (name, args);
}

/// Pulls an issue / PR number out of args like `#42`, `42` or a GitHub URL.
int? parseNumber(String args) {
  final m = RegExp(r'(?:#|/(?:issues|pull)/)?(\d+)').firstMatch(args);
  return m == null ? null : int.tryParse(m.group(1)!);
}
