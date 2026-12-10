import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../github/github_state.dart';
import '../../github/models.dart';
import '../pulls/ai_review.dart' show decodeJsonObject;

typedef IssueListKey = ({RepoRef repo, bool open});
typedef IssueKey = ({RepoRef repo, int number});

final issueListProvider = FutureProvider.autoDispose.family<List<Issue>, IssueListKey>((ref, key) {
  return requireGitHub(ref).issues(key.repo, state: key.open ? 'open' : 'closed');
});

final issueProvider = FutureProvider.autoDispose.family<Issue, IssueKey>((ref, key) {
  return requireGitHub(ref).issue(key.repo, key.number);
});

final issueCommentsProvider = FutureProvider.autoDispose.family<List<Comment>, IssueKey>((ref, key) {
  return requireGitHub(ref).issueComments(key.repo, key.number);
});

/// Case-insensitive match on title, number, author and labels; every word in
/// [query] must appear.
bool issueMatches(Issue issue, String query, {String? label}) {
  if (label != null && !issue.labels.contains(label)) return false;
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  final hay = [issue.title, '#${issue.number}', issue.author.login, ...issue.labels].join(' ').toLowerCase();
  return q.split(RegExp(r'\s+')).every(hay.contains);
}

// ── Draft with AI ────────────────────────────────────────────────────────

const issueDraftSystem =
    'You turn rough notes into clear, well-structured GitHub issues. Never '
    'invent facts, versions or stack traces that are not in the notes. '
    'Reply with a single JSON object and nothing else.';

String buildIssueDraftPrompt(String notes, RepoRef repo) => '''
Write a GitHub issue for the repository ${repo.fullName} from these rough notes:

"""
${notes.trim()}
"""

Make the title short, specific and imperative (max ~70 characters, no trailing period).
Write the body in Markdown with sections that fit the notes, e.g. "## Summary", "## Steps to reproduce", "## Expected", "## Actual" for bugs, or "## Problem", "## Proposal", "## Acceptance criteria" for features. Leave out sections the notes give no information for.

Respond with JSON only: {"title": "...", "body": "..."}''';

/// Parses the model's draft; throws [FormatException] when unusable.
({String title, String body}) parseIssueDraft(String raw) {
  final j = decodeJsonObject(raw);
  var title = '${j['title'] ?? ''}'.trim();
  final body = '${j['body'] ?? ''}'.trim();
  if (title.isEmpty) throw const FormatException('The draft had no title.');
  if (title.endsWith('.')) title = title.substring(0, title.length - 1);
  return (title: title, body: body);
}
