/// Pure logic behind the AI pull-request review: prompt building, response
/// parsing and validating line comments against the PR's patches.
library;

import 'dart:convert';

import '../../github/models.dart';

enum ReviewRisk {
  low,
  medium,
  high;

  static ReviewRisk parse(Object? v) => switch ('$v'.trim().toLowerCase()) {
    'low' => ReviewRisk.low,
    'high' || 'critical' => ReviewRisk.high,
    _ => ReviewRisk.medium,
  };
}

enum CommentSeverity {
  nit,
  suggestion,
  issue;

  static CommentSeverity parse(Object? v) => switch ('$v'.trim().toLowerCase()) {
    'nit' || 'nitpick' || 'style' => CommentSeverity.nit,
    'issue' || 'bug' || 'error' || 'blocker' || 'high' => CommentSeverity.issue,
    _ => CommentSeverity.suggestion,
  };
}

class AiReviewComment {
  const AiReviewComment({
    required this.path,
    required this.line,
    required this.body,
    this.severity = CommentSeverity.suggestion,
    this.problem,
  });

  final String path;
  final int line;
  final String body;
  final CommentSeverity severity;

  /// Why the comment can't be posted inline (null when it can).
  final String? problem;

  bool get isValid => problem == null;

  AiReviewComment withProblem(String? problem) => AiReviewComment(
    path: path,
    line: line,
    body: body,
    severity: severity,
    problem: problem,
  );
}

class AiReview {
  const AiReview({
    required this.summary,
    required this.risk,
    this.comments = const [],
  });

  final String summary;
  final ReviewRisk risk;
  final List<AiReviewComment> comments;
}

/// Returns the first balanced `{...}` object in [raw], ignoring Markdown
/// fences and any chatter around it. Braces inside JSON strings are skipped.
String? extractJsonObject(String raw) {
  var text = raw.trim();
  final fence = RegExp(r'```(?:json|JSON)?\s*\n?([\s\S]*?)```').firstMatch(text);
  if (fence != null && fence.group(1)!.contains('{')) text = fence.group(1)!;
  final start = text.indexOf('{');
  if (start < 0) return null;
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (var i = start; i < text.length; i++) {
    final c = text[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == r'\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth == 0) return text.substring(start, i + 1);
    }
  }
  return null;
}

/// Decodes the first JSON object in [raw] or throws a [FormatException].
Map<String, Object?> decodeJsonObject(String raw) {
  final json = extractJsonObject(raw);
  if (json == null) {
    throw const FormatException('The model did not return JSON.');
  }
  final decoded = jsonDecode(json);
  if (decoded is! Map) throw const FormatException('Expected a JSON object.');
  return decoded.cast<String, Object?>();
}

/// Parses the model's review reply. Tolerates fences, prose around the JSON,
/// stringly-typed numbers and unknown enum values.
AiReview parseAiReview(String raw) {
  final j = decodeJsonObject(raw);
  final comments = <AiReviewComment>[];
  final list = j['comments'];
  if (list is List) {
    for (final c in list) {
      if (c is! Map) continue;
      final path = '${c['path'] ?? c['file'] ?? ''}'.trim();
      final lineRaw = c['line'] ?? c['new_line'];
      final line = lineRaw is num ? lineRaw.toInt() : int.tryParse('${lineRaw ?? ''}'.trim());
      final body = '${c['body'] ?? c['comment'] ?? ''}'.trim();
      if (path.isEmpty || body.isEmpty) continue;
      comments.add(
        AiReviewComment(
          path: path,
          line: line ?? 0,
          body: body,
          severity: CommentSeverity.parse(c['severity']),
        ),
      );
    }
  }
  final summary = '${j['summary'] ?? ''}'.trim();
  return AiReview(
    summary: summary.isEmpty ? 'No summary provided.' : summary,
    risk: ReviewRisk.parse(j['risk']),
    comments: comments,
  );
}

final _hunkHeader = RegExp(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@');

/// New-file line numbers a review comment may target in [patch]: added and
/// context lines (side RIGHT).
Set<int> commentableLines(String patch) {
  final lines = <int>{};
  var newN = 0;
  var remaining = 0;
  for (final line in patch.split('\n')) {
    final m = _hunkHeader.firstMatch(line);
    if (m != null) {
      newN = int.parse(m.group(1)!);
      remaining = m.group(2) == null ? 1 : int.parse(m.group(2)!);
      continue;
    }
    if (remaining <= 0) continue;
    if (line.startsWith('-') || line.startsWith(r'\')) continue;
    // '+' added, ' ' context; a bare empty line is context whose space got trimmed.
    lines.add(newN++);
    remaining--;
  }
  return lines;
}

/// Flags comments whose file isn't in the PR or whose line isn't part of the
/// diff, so they're never posted inline (GitHub rejects the whole review).
List<AiReviewComment> validateComments(List<AiReviewComment> comments, List<PrFile> files) {
  final byPath = {for (final f in files) f.path: f};
  final cache = <String, Set<int>>{};
  return [
    for (final c in comments)
      c.withProblem(() {
        final file = byPath[c.path];
        if (file == null) return 'File not in this PR';
        final patch = file.patch;
        if (patch == null) return 'No diff available for this file';
        if (c.line <= 0) return 'Missing line number';
        final ok = cache.putIfAbsent(c.path, () => commentableLines(patch)).contains(c.line);
        return ok ? null : 'Line ${c.line} is not part of the diff';
      }()),
  ];
}

/// [patch] with each line prefixed by its new-file line number (blank for
/// removed lines), so the model can cite lines precisely.
String numberPatch(String patch) {
  final out = StringBuffer();
  var newN = 0;
  for (final line in patch.split('\n')) {
    final m = _hunkHeader.firstMatch(line);
    if (m != null) {
      newN = int.parse(m.group(1)!);
      out.writeln(line);
    } else if (line.startsWith('-') || line.startsWith(r'\')) {
      out.writeln('      $line');
    } else {
      out.writeln('${'$newN'.padLeft(5)} $line');
      newN++;
    }
  }
  return out.toString();
}

class ReviewPrompt {
  const ReviewPrompt({
    required this.prompt,
    required this.includedFiles,
    required this.omittedFiles,
    required this.truncatedFiles,
  });

  final String prompt;
  final int includedFiles;

  /// Files left out entirely (no patch, or over the total budget).
  final List<String> omittedFiles;

  /// Files whose patch was cut short.
  final List<String> truncatedFiles;

  bool get isPartial => omittedFiles.isNotEmpty || truncatedFiles.isNotEmpty;
}

const aiReviewSystem =
    'You are a meticulous senior engineer reviewing a GitHub pull request. '
    'Focus on correctness, security, performance and maintainability; skip '
    'praise and trivia. Reply with a single JSON object and nothing else.';

/// Builds the review prompt, keeping the patches within [budget] characters
/// (and each file within [perFileBudget]).
ReviewPrompt buildReviewPrompt(
  PullRequest pr,
  List<PrFile> files, {
  int budget = 120000,
  int perFileBudget = 24000,
}) {
  final omitted = <String>[];
  final truncated = <String>[];
  final diffs = StringBuffer();
  var used = 0;
  var included = 0;
  for (final f in files) {
    final patch = f.patch;
    if (patch == null || patch.isEmpty) {
      omitted.add(f.path);
      continue;
    }
    var numbered = numberPatch(patch);
    if (used >= budget) {
      omitted.add(f.path);
      continue;
    }
    final room = (budget - used).clamp(0, perFileBudget);
    if (numbered.length > room) {
      final cut = numbered.lastIndexOf('\n', room);
      numbered = '${numbered.substring(0, cut > 0 ? cut : room)}\n… (patch truncated)\n';
      truncated.add(f.path);
    }
    diffs
      ..writeln('### ${f.path} (${f.status}, +${f.additions} −${f.deletions})')
      ..writeln('```diff')
      ..write(numbered)
      ..writeln('```')
      ..writeln();
    used += numbered.length;
    included++;
  }

  final body = pr.body.trim().isEmpty ? '(no description)' : pr.body.trim();
  final prompt = StringBuffer()
    ..writeln('Review pull request #${pr.number} in ${pr.repo.fullName}.')
    ..writeln()
    ..writeln('Title: ${pr.title}')
    ..writeln('Branches: ${pr.headRef} → ${pr.baseRef}')
    ..writeln()
    ..writeln('Description:')
    ..writeln(body.length > 6000 ? '${body.substring(0, 6000)}…' : body)
    ..writeln()
    ..writeln('Changed files (each line is prefixed with its line number in the NEW file; removed lines have no number):')
    ..writeln()
    ..write(diffs);
  if (omitted.isNotEmpty || truncated.isNotEmpty) {
    prompt.writeln(
      'Note: the diff was shortened to fit. '
      '${omitted.isEmpty ? '' : 'Not shown: ${omitted.join(', ')}. '}'
      '${truncated.isEmpty ? '' : 'Cut short: ${truncated.join(', ')}.'}',
    );
    prompt.writeln();
  }
  prompt.writeln('''
Respond with JSON only, exactly this shape:
{"summary": "2-5 sentence overview of the change and your verdict (Markdown allowed)",
 "risk": "low" | "medium" | "high",
 "comments": [{"path": "file path as shown above", "line": <number from the NEW file; must be a numbered (added or unchanged) line shown in the diff>, "body": "specific, actionable feedback", "severity": "nit" | "suggestion" | "issue"}]}
Only comment where there is something worth changing. Use an empty array if the change looks good.''');

  return ReviewPrompt(
    prompt: prompt.toString(),
    includedFiles: included,
    omittedFiles: omitted,
    truncatedFiles: truncated,
  );
}

/// Composes the review body: the summary plus any selected comments that
/// can't be attached to a line.
String composeReviewBody(String summary, ReviewRisk risk, List<AiReviewComment> unanchored) {
  final b = StringBuffer(summary.trim());
  b.write('\n\n**Risk:** ${risk.name}');
  if (unanchored.isNotEmpty) {
    b.write('\n\n**Additional notes**\n');
    for (final c in unanchored) {
      final where = c.line > 0 ? '${c.path}:${c.line}' : c.path;
      b.write('\n- `$where` — ${c.body}');
    }
  }
  return b.toString();
}
