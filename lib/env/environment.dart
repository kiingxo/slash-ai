/// Where an agent works: a server over SSH or a workspace on this device.
///
/// Both expose the same operations (read, write, edit, exec), so one set of
/// agent tools drives either. Every file change goes through a
/// [ChangeJournal] so it can be reviewed and undone.
library;

import 'command_policy.dart';

enum EnvKind { server, workspace }

class ExecResult {
  const ExecResult({
    required this.exitCode,
    required this.stdout,
    this.stderr = '',
    this.elapsed = Duration.zero,
    this.truncated = false,
    this.where = '',
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final Duration elapsed;
  final bool truncated;

  /// Which runner executed it, e.g. `sandbox`, `device`, `prod-1`.
  final String where;

  String get combined {
    final out = stdout.trimRight();
    final err = stderr.trimRight();
    if (err.isEmpty) return out;
    if (out.isEmpty) return err;
    return '$out\n$err';
  }
}

class EnvException implements Exception {
  const EnvException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// One reversible file change.
class JournalEntry {
  const JournalEntry({
    required this.path,
    required this.before,
    required this.after,
    required this.at,
    this.backup,
    this.sessionId,
  });

  final String path;

  /// Null when the file did not exist.
  final String? before;

  /// Null when the change deleted the file.
  final String? after;
  final DateTime at;

  /// Where a copy of [before] was saved on the host, when one was.
  final String? backup;
  final String? sessionId;

  Map<String, Object?> toJson() => {
    'path': path,
    'before': before,
    'after': after,
    'at': at.toIso8601String(),
    'backup': ?backup,
    'session': ?sessionId,
  };

  static JournalEntry fromJson(Map<String, Object?> j) => JournalEntry(
    path: j['path']! as String,
    before: j['before'] as String?,
    after: j['after'] as String?,
    at: DateTime.tryParse('${j['at']}') ?? DateTime.now(),
    backup: j['backup'] as String?,
    sessionId: j['session'] as String?,
  );
}

/// Ordered record of file changes on one environment, newest last.
class ChangeJournal {
  ChangeJournal({List<JournalEntry>? entries, this.onChanged}) : _entries = entries ?? [];

  static const maxEntries = 200;

  final List<JournalEntry> _entries;
  void Function(ChangeJournal journal)? onChanged;

  List<JournalEntry> get entries => List.unmodifiable(_entries);
  bool get isEmpty => _entries.isEmpty;

  void record(JournalEntry e) {
    _entries.add(e);
    if (_entries.length > maxEntries) _entries.removeRange(0, _entries.length - maxEntries);
    onChanged?.call(this);
  }

  void removeWhere(bool Function(JournalEntry e) test) {
    _entries.removeWhere(test);
    onChanged?.call(this);
  }

  /// The original content of each touched path, oldest change first.
  Map<String, String?> originals({String? sessionId}) {
    final out = <String, String?>{};
    for (final e in _entries) {
      if (sessionId != null && e.sessionId != sessionId) continue;
      out.putIfAbsent(e.path, () => e.before);
    }
    return out;
  }

  List<Map<String, Object?>> toJson() => [for (final e in _entries) e.toJson()];

  static ChangeJournal fromJson(Object? json) => ChangeJournal(
    entries: [
      if (json is List)
        for (final e in json)
          if (e is Map) JournalEntry.fromJson(e.cast<String, Object?>()),
    ],
  );
}

abstract class AgentEnvironment {
  String get id;

  /// Short display name, e.g. `prod-1` or `slash-ai@main`.
  String get name;
  EnvKind get kind;

  /// Human description of where commands run, for prompts.
  String get describe;

  /// Current working directory, persisted across [exec] calls.
  String get cwd;

  ExecPolicy get policy;
  ChangeJournal get journal;

  /// Session that changes are attributed to; set by the agent run.
  String? activeSession;

  /// Resolves [path] against [cwd]. Servers use absolute POSIX paths;
  /// workspaces use `/`-rooted paths inside the checkout.
  String resolve(String path);

  /// File content, or null when the file does not exist.
  Future<String?> read(String path);

  /// Writes [content] (creating parents) and journals the change.
  Future<void> write(String path, String content);

  /// Deletes a file and journals it. False when it did not exist.
  Future<bool> delete(String path);

  Future<ExecResult> exec(String command, {Duration timeout = const Duration(minutes: 2)});

  CommandClass classify(String command) => classifyCommand(command);

  bool needsApproval(String command) => policy.needsApproval(classify(command));

  /// Reverts [entry]'s file to its content before that change.
  Future<void> undo(JournalEntry entry) async {
    if (entry.before == null) {
      await _rawDelete(entry.path);
    } else {
      await _rawWrite(entry.path, entry.before!);
    }
    journal.removeWhere((e) => identical(e, entry));
  }

  /// Restores every file a session touched to its state before the session.
  Future<int> rewindSession(String sessionId) async {
    final originals = journal.originals(sessionId: sessionId);
    for (final MapEntry(key: path, value: before) in originals.entries) {
      if (before == null) {
        await _rawDelete(path);
      } else {
        await _rawWrite(path, before);
      }
    }
    journal.removeWhere((e) => e.sessionId == sessionId);
    return originals.length;
  }

  /// Write without journaling; used by undo.
  Future<void> _rawWrite(String path, String content) => rawWrite(path, content);
  Future<void> _rawDelete(String path) => rawDelete(path);

  Future<void> rawWrite(String path, String content);
  Future<void> rawDelete(String path);
}

/// Replaces exactly one occurrence of [oldText] (or all with [all]).
/// Throws with a message the model can act on when the match is ambiguous.
String applyEdit(String content, String oldText, String newText, {bool all = false, String path = ''}) {
  if (oldText.isEmpty) throw const EnvException('old_text is empty. Use write_file to create or replace a whole file.');
  if (oldText == newText) throw const EnvException('old_text and new_text are identical; nothing to change.');
  var count = 0;
  var at = content.indexOf(oldText);
  while (at >= 0) {
    count++;
    at = content.indexOf(oldText, at + oldText.length);
  }
  if (count == 0) {
    // Common model mistake: CRLF files or trailing whitespace differences.
    if (content.contains('\r\n') && !oldText.contains('\r\n')) {
      return applyEdit(content, oldText.replaceAll('\n', '\r\n'), newText.replaceAll('\n', '\r\n'), all: all, path: path);
    }
    throw EnvException(
      'old_text was not found in $path. Read the file again and copy the exact text, '
      'including indentation and line breaks.',
    );
  }
  if (count > 1 && !all) {
    throw EnvException(
      'old_text matches $count places in $path. Include more surrounding lines to make it unique, '
      'or set replace_all to true.',
    );
  }
  return all ? content.replaceAll(oldText, newText) : content.replaceFirst(oldText, newText);
}
