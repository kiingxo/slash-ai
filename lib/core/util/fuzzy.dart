/// Subsequence fuzzy matcher used by the command palette and quick-open.
///
/// Returns null when [query] is not a subsequence of [text]. Higher scores are
/// better: contiguous runs, word-boundary hits and early matches are rewarded.
FuzzyMatch? fuzzyMatch(String query, String text) {
  final q = query.toLowerCase().replaceAll(' ', '');
  if (q.isEmpty) return FuzzyMatch(0, const []);
  final t = text.toLowerCase();

  final positions = <int>[];
  var score = 0;
  var qi = 0;
  var previous = -2;

  for (var ti = 0; ti < t.length && qi < q.length; ti++) {
    if (t.codeUnitAt(ti) != q.codeUnitAt(qi)) continue;

    var bonus = 1;
    if (ti == previous + 1) bonus += 5;
    if (ti == 0 || _isBoundary(text, ti)) bonus += 8;
    if (ti < 4) bonus += 2;
    score += bonus;
    positions.add(ti);
    previous = ti;
    qi++;
  }

  if (qi < q.length) return null;
  // Prefer shorter candidates when everything else is equal.
  score -= (t.length - q.length) ~/ 8;
  if (t.startsWith(q)) score += 20;
  return FuzzyMatch(score, positions);
}

bool _isBoundary(String text, int i) {
  final prev = text[i - 1];
  final cur = text[i];
  if ('/_-. :#'.contains(prev)) return true;
  // camelCase hump
  return prev.toLowerCase() == prev && cur.toUpperCase() == cur &&
      cur.toLowerCase() != cur;
}

class FuzzyMatch {
  const FuzzyMatch(this.score, this.positions);

  final int score;

  /// Indices in the candidate text that matched, for highlighting.
  final List<int> positions;
}

/// Ranks [items] by fuzzy score against [query], dropping non-matches.
List<T> fuzzyRank<T>(
  String query,
  Iterable<T> items,
  String Function(T) textOf, {
  int? limit,
}) {
  if (query.trim().isEmpty) {
    final all = items.toList();
    return limit == null ? all : all.take(limit).toList();
  }
  final scored = <(T, int)>[];
  for (final item in items) {
    final match = fuzzyMatch(query, textOf(item));
    if (match != null) scored.add((item, match.score));
  }
  scored.sort((a, b) => b.$2.compareTo(a.$2));
  final ranked = scored.map((e) => e.$1);
  return (limit == null ? ranked : ranked.take(limit)).toList();
}
