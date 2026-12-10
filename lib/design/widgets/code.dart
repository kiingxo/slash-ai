import 'package:flutter/material.dart';

import '../../core/util/line_diff.dart';
import '../theme.dart';
import '../tokens.dart';
import 'primitives.dart';

/// Monospace block with a header and copy button.
class CodeBlock extends StatelessWidget {
  const CodeBlock({
    super.key,
    required this.code,
    this.label,
    this.maxHeight,
    this.wrap = false,
  });

  final String code;
  final String? label;
  final double? maxHeight;
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = SelectableText(
      code,
      style: SlashTheme.mono(size: 12.5, color: p.text),
    );
    Widget body = Padding(
      padding: const EdgeInsets.all(Space.md),
      child: wrap
          ? text
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: text,
            ),
    );
    if (maxHeight != null) {
      body = ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight!),
        child: SingleChildScrollView(child: body),
      );
    }
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: p.canvas,
        borderRadius: const BorderRadius.all(Radii.md),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.only(left: Space.md),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label ?? 'output',
                    style: SlashTheme.mono(size: 11.5, color: p.textMuted),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: 'Copy',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: () => copyToClipboard(context, code),
                  icon: const Icon(Icons.copy_rounded),
                ),
              ],
            ),
          ),
          body,
        ],
      ),
    );
  }
}

/// Renders a diff — from two texts or from a GitHub unified patch.
class DiffView extends StatelessWidget {
  const DiffView._({super.key, required this.rows});

  factory DiffView.compare({
    Key? key,
    required String before,
    required String after,
    int context = 3,
  }) {
    final diff = LineDiff.compute(before, after);
    final rows = <DiffRow>[];
    for (final hunk in diff.hunks(context: context)) {
      rows.add(DiffRow.header(hunk.header));
      for (final l in hunk.lines) {
        rows.add(DiffRow(l.op, l.text, l.oldNumber, l.newNumber));
      }
    }
    return DiffView._(key: key, rows: rows);
  }

  /// Parses the `patch` field GitHub returns for changed files.
  factory DiffView.patch(String patch, {Key? key}) {
    final rows = <DiffRow>[];
    var oldN = 0;
    var newN = 0;
    final header = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
    for (final line in patch.split('\n')) {
      final m = header.firstMatch(line);
      if (m != null) {
        oldN = int.parse(m.group(1)!);
        newN = int.parse(m.group(2)!);
        rows.add(DiffRow.header(line));
      } else if (line.startsWith('+')) {
        rows.add(DiffRow(DiffOp.insert, line.substring(1), null, newN++));
      } else if (line.startsWith('-')) {
        rows.add(DiffRow(DiffOp.delete, line.substring(1), oldN++, null));
      } else if (line.startsWith(r'\')) {
        continue;
      } else {
        final text = line.isEmpty ? '' : line.substring(1);
        rows.add(DiffRow(DiffOp.equal, text, oldN++, newN++));
      }
    }
    return DiffView._(key: key, rows: rows);
  }

  final List<DiffRow> rows;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: Text('No textual changes', style: TextStyle(color: p.textMuted)),
      );
    }
    final mono = SlashTheme.mono(size: 12, color: p.text);
    final gutter = SlashTheme.mono(size: 11, color: p.textFaint);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: IntrinsicWidth(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final row in rows)
              if (row.header != null)
                Container(
                  color: p.accentSoft,
                  padding: const EdgeInsets.symmetric(
                    horizontal: Space.md,
                    vertical: 4,
                  ),
                  child: Text(row.header!, style: gutter.copyWith(color: p.accent)),
                )
              else
                Container(
                  color: switch (row.op) {
                    DiffOp.insert => p.diffAdd,
                    DiffOp.delete => p.diffDelete,
                    DiffOp.equal => null,
                  },
                  child: Row(
                    children: [
                      SizedBox(
                        width: 40,
                        child: Text(
                          '${row.oldN ?? ''}',
                          textAlign: TextAlign.right,
                          style: gutter,
                        ),
                      ),
                      SizedBox(
                        width: 40,
                        child: Text(
                          '${row.newN ?? ''}',
                          textAlign: TextAlign.right,
                          style: gutter,
                        ),
                      ),
                      SizedBox(
                        width: 22,
                        child: Text(
                          switch (row.op) {
                            DiffOp.insert => '+',
                            DiffOp.delete => '−',
                            DiffOp.equal => '',
                          },
                          textAlign: TextAlign.center,
                          style: mono.copyWith(
                            color: row.op == DiffOp.insert
                                ? p.success
                                : p.danger,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: Space.lg),
                        child: Text(row.text, style: mono, softWrap: false),
                      ),
                    ],
                  ),
                ),
          ],
        ),
      ),
    );
  }
}

class DiffRow {
  DiffRow(this.op, this.text, this.oldN, this.newN) : header = null;
  DiffRow.header(this.header)
    : op = DiffOp.equal,
      text = '',
      oldN = null,
      newN = null;

  final DiffOp op;
  final String text;
  final int? oldN;
  final int? newN;
  final String? header;
}

/// "+12 −3" change counter.
class DiffStat extends StatelessWidget {
  const DiffStat({super.key, required this.additions, required this.deletions});

  final int additions;
  final int deletions;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final style = SlashTheme.mono(size: 12, weight: FontWeight.w600);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('+$additions', style: style.copyWith(color: p.success)),
        const SizedBox(width: 6),
        Text('−$deletions', style: style.copyWith(color: p.danger)),
      ],
    );
  }
}
