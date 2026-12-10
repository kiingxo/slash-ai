/// Line-based diff (Myers' O(ND) algorithm) with unified hunks.
library;

enum DiffOp { equal, insert, delete }

class DiffLine {
  const DiffLine(this.op, this.text, {this.oldNumber, this.newNumber});

  final DiffOp op;
  final String text;
  final int? oldNumber;
  final int? newNumber;
}

class DiffHunk {
  const DiffHunk(this.oldStart, this.newStart, this.lines);

  final int oldStart;
  final int newStart;
  final List<DiffLine> lines;

  int get oldLength => lines.where((l) => l.op != DiffOp.insert).length;
  int get newLength => lines.where((l) => l.op != DiffOp.delete).length;

  String get header => '@@ -$oldStart,$oldLength +$newStart,$newLength @@';
}

class LineDiff {
  LineDiff._(this.lines);

  /// Every line of both files, tagged.
  final List<DiffLine> lines;

  int get additions => lines.where((l) => l.op == DiffOp.insert).length;
  int get deletions => lines.where((l) => l.op == DiffOp.delete).length;
  bool get isEmpty => additions == 0 && deletions == 0;

  factory LineDiff.compute(String before, String after) {
    final a = _split(before);
    final b = _split(after);
    return LineDiff._(_myers(a, b));
  }

  /// Groups changes into hunks with [context] lines of surrounding context.
  List<DiffHunk> hunks({int context = 3}) {
    final changed = <int>[
      for (var i = 0; i < lines.length; i++)
        if (lines[i].op != DiffOp.equal) i,
    ];
    if (changed.isEmpty) return const [];

    final ranges = <(int, int)>[];
    var start = (changed.first - context).clamp(0, lines.length - 1);
    var end = (changed.first + context).clamp(0, lines.length - 1);
    for (final i in changed.skip(1)) {
      final s = (i - context).clamp(0, lines.length - 1);
      final e = (i + context).clamp(0, lines.length - 1);
      if (s <= end + 1) {
        end = e;
      } else {
        ranges.add((start, end));
        start = s;
        end = e;
      }
    }
    ranges.add((start, end));

    return [
      for (final (s, e) in ranges)
        DiffHunk(
          _firstNumber(s, (l) => l.oldNumber),
          _firstNumber(s, (l) => l.newNumber),
          lines.sublist(s, e + 1),
        ),
    ];
  }

  int _firstNumber(int from, int? Function(DiffLine) pick) {
    for (var i = from; i < lines.length; i++) {
      final n = pick(lines[i]);
      if (n != null) return n;
    }
    return 0;
  }

  /// Renders a unified diff, as `git diff` would.
  String unified({String path = 'file', int context = 3}) {
    final out = StringBuffer('--- a/$path\n+++ b/$path\n');
    for (final hunk in hunks(context: context)) {
      out.writeln(hunk.header);
      for (final line in hunk.lines) {
        final sign = switch (line.op) {
          DiffOp.equal => ' ',
          DiffOp.insert => '+',
          DiffOp.delete => '-',
        };
        out.writeln('$sign${line.text}');
      }
    }
    return out.toString();
  }

  static List<String> _split(String text) {
    if (text.isEmpty) return const [];
    final parts = text.split('\n');
    if (parts.last.isEmpty) parts.removeLast();
    return parts;
  }

  static List<DiffLine> _myers(List<String> a, List<String> b) {
    final n = a.length;
    final m = b.length;
    final max = n + m;
    if (max == 0) return const [];

    final v = List<int>.filled(2 * max + 2, 0);
    final trace = <List<int>>[];

    outer:
    for (var d = 0; d <= max; d++) {
      trace.add(List<int>.of(v));
      for (var k = -d; k <= d; k += 2) {
        final idx = k + max;
        var x = (k == -d || (k != d && v[idx - 1] < v[idx + 1]))
            ? v[idx + 1]
            : v[idx - 1] + 1;
        var y = x - k;
        while (x < n && y < m && a[x] == b[y]) {
          x++;
          y++;
        }
        v[idx] = x;
        if (x >= n && y >= m) break outer;
      }
    }

    // Backtrack through the saved frontiers.
    final result = <DiffLine>[];
    var x = n;
    var y = m;
    for (var d = trace.length - 1; d >= 0; d--) {
      final vd = trace[d];
      final k = x - y;
      final prevK = (k == -d || (k != d && vd[k - 1 + max] < vd[k + 1 + max]))
          ? k + 1
          : k - 1;
      final prevX = d == 0 ? 0 : vd[prevK + max];
      final prevY = prevX - prevK;

      while (x > prevX && y > prevY) {
        result.add(
          DiffLine(DiffOp.equal, a[x - 1], oldNumber: x, newNumber: y),
        );
        x--;
        y--;
      }
      if (d > 0) {
        if (x == prevX) {
          result.add(DiffLine(DiffOp.insert, b[y - 1], newNumber: y));
        } else {
          result.add(DiffLine(DiffOp.delete, a[x - 1], oldNumber: x));
        }
      }
      x = prevX;
      y = prevY;
    }
    return result.reversed.toList();
  }
}
