import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../github/models.dart';
import 'actions_state.dart';
import 'ci_logic.dart';
import 'run_widgets.dart';

const _lineHeight = 18.0;
const _fontSize = 12.0;
const _maxRenderedChars = 2000;

/// Opens a job's log full-screen on phones and in a large dialog on wide
/// screens.
Future<void> showJobLog(BuildContext context, {required RepoRef repo, required Job job}) {
  final viewer = JobLogViewer(repo: repo, job: job);
  if (context.isCompact) {
    return showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: false,
      builder: (_) => FractionallySizedBox(heightFactor: 1, child: viewer),
    );
  }
  return showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      insetPadding: const EdgeInsets.all(Space.xl),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1200, maxHeight: 900), child: viewer),
    ),
  );
}

/// Monospace log viewer with search, jump-to-error and copy.
class JobLogViewer extends ConsumerStatefulWidget {
  const JobLogViewer({super.key, required this.repo, required this.job});

  final RepoRef repo;
  final Job job;

  @override
  ConsumerState<JobLogViewer> createState() => _JobLogViewerState();
}

class _JobLogViewerState extends ConsumerState<JobLogViewer> {
  final _vertical = ScrollController();
  final _horizontal = ScrollController();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();

  bool _stripTimestamps = true;
  bool _searching = false;
  String _query = '';
  int _current = 0;

  String? _raw;
  List<String> _lines = const [];
  List<int> _matches = const [];
  Set<int> _errors = const {};

  @override
  void dispose() {
    _vertical.dispose();
    _horizontal.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _prepare(String raw) {
    if (identical(raw, _raw)) return;
    _raw = raw;
    _recompute();
  }

  void _recompute() {
    _lines = cleanLog(_raw ?? '', stripTimestamps: _stripTimestamps);
    _errors = errorLines(_lines).toSet();
    _matches = searchLines(_lines, _query);
    _current = _matches.isEmpty ? 0 : _current.clamp(0, _matches.length - 1);
  }

  void _scrollTo(int line) {
    if (!_vertical.hasClients) return;
    final pos = _vertical.position;
    final target = (line * _lineHeight - pos.viewportDimension / 3).clamp(0.0, pos.maxScrollExtent);
    _vertical.animateTo(target, duration: Motion.medium, curve: Motion.curve);
  }

  void _onQuery(String q) {
    setState(() {
      _query = q;
      _current = 0;
      _matches = searchLines(_lines, q);
    });
    if (_matches.isNotEmpty) _scrollTo(_matches.first);
  }

  void _step(int delta) {
    if (_matches.isEmpty) return;
    setState(() => _current = (_current + delta) % _matches.length);
    _scrollTo(_matches[_current]);
  }

  void _jumpToError() {
    final first = firstErrorLine(_lines);
    if (first == null) {
      showToast(context, 'No error lines found in this log');
      return;
    }
    _scrollTo(first);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final log = ref.watch(jobLogProvider((repo: widget.repo, jobId: widget.job.id)));
    if (log.hasValue) _prepare(log.requireValue);

    return Material(
      color: p.surface,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _openSearch,
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): _openSearch,
        },
        child: Focus(
          autofocus: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(context),
              if (_searching) _searchBar(context),
              Divider(height: 1, color: p.border),
              Expanded(
                child: AsyncView(
                  value: log,
                  onRetry: () => ref.invalidate(jobLogProvider((repo: widget.repo, jobId: widget.job.id))),
                  loading: const LoadingState(label: 'Downloading log…'),
                  data: (_) => _lines.isEmpty
                      ? const EmptyState(
                          icon: Icons.notes_rounded,
                          title: 'Empty log',
                          message: 'GitHub returned no output for this job yet. Logs appear once a job has started.',
                        )
                      : _logBody(context),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openSearch() {
    setState(() => _searching = true);
    _searchFocus.requestFocus();
  }

  Widget _header(BuildContext context) {
    final p = context.palette;
    final hasLines = _lines.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.xs, Space.sm),
      child: Row(
        children: [
          RunStatusIcon(widget.job.status),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.job.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                if (hasLines)
                  Text(
                    '${_lines.length} lines · ${_errors.length} error-like',
                    style: TextStyle(fontSize: 11.5, color: p.textMuted),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Search (⌘F)',
            isSelected: _searching,
            onPressed: hasLines
                ? () => _searching ? setState(() => _searching = false) : _openSearch()
                : null,
            icon: const Icon(Icons.search_rounded, size: 20),
          ),
          IconButton(
            tooltip: 'Jump to first error',
            onPressed: hasLines ? _jumpToError : null,
            icon: Icon(Icons.error_outline_rounded, size: 20, color: hasLines && _errors.isNotEmpty ? p.danger : null),
          ),
          IconButton(
            tooltip: _stripTimestamps ? 'Show timestamps' : 'Hide timestamps',
            isSelected: !_stripTimestamps,
            onPressed: hasLines
                ? () => setState(() {
                    _stripTimestamps = !_stripTimestamps;
                    _recompute();
                  })
                : null,
            icon: const Icon(Icons.schedule_rounded, size: 20),
          ),
          IconButton(
            tooltip: 'Copy log',
            onPressed: hasLines ? () => copyToClipboard(context, _lines.join('\n'), label: 'Log copied') : null,
            icon: const Icon(Icons.copy_rounded, size: 19),
          ),
          IconButton(
            tooltip: 'Close',
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _searchBar(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.sm, Space.sm),
      child: Row(
        children: [
          Expanded(
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => _step(-1),
                const SingleActivator(LogicalKeyboardKey.escape): () => setState(() => _searching = false),
              },
              child: TextField(
                controller: _search,
                focusNode: _searchFocus,
                onChanged: _onQuery,
                onSubmitted: (_) {
                  _step(1);
                  _searchFocus.requestFocus();
                },
                style: SlashTheme.mono(size: 13, color: p.text),
                decoration: const InputDecoration(
                  isDense: true,
                  prefixIcon: Icon(Icons.search_rounded, size: 18),
                  hintText: 'Find in log',
                ),
              ),
            ),
          ),
          const SizedBox(width: Space.sm),
          SizedBox(
            width: 64,
            child: Text(
              _query.trim().isEmpty ? '' : _matches.isEmpty ? '0/0' : '${_current + 1}/${_matches.length}',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: _matches.isEmpty && _query.isNotEmpty ? p.danger : p.textMuted),
            ),
          ),
          IconButton(
            tooltip: 'Previous',
            onPressed: _matches.isEmpty ? null : () => _step(-1),
            icon: const Icon(Icons.keyboard_arrow_up_rounded),
          ),
          IconButton(
            tooltip: 'Next',
            onPressed: _matches.isEmpty ? null : () => _step(1),
            icon: const Icon(Icons.keyboard_arrow_down_rounded),
          ),
        ],
      ),
    );
  }

  Widget _logBody(BuildContext context) {
    final p = context.palette;
    final style = SlashTheme.mono(size: _fontSize, color: p.text).copyWith(height: _lineHeight / _fontSize);
    final charWidth = (TextPainter(
      text: TextSpan(text: 'M', style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout()).width;
    final longest = _lines.fold<int>(0, (m, l) => math.max(m, math.min(l.length, _maxRenderedChars)));
    final gutterDigits = '${_lines.length}'.length;
    final gutter = gutterDigits * charWidth + Space.lg;
    final currentLine = _matches.isEmpty ? -1 : _matches[_current];
    final matchSet = _matches.toSet();
    final q = _query.trim().toLowerCase();

    return ColoredBox(
      color: p.canvas,
      child: LayoutBuilder(
        builder: (context, box) {
          final contentWidth = math.max(box.maxWidth, gutter + longest * charWidth + Space.xl * 2);
          return Scrollbar(
            controller: _horizontal,
            child: SingleChildScrollView(
              controller: _horizontal,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: contentWidth,
                height: box.maxHeight,
                child: Scrollbar(
                  controller: _vertical,
                  child: ListView.builder(
                    controller: _vertical,
                    padding: const EdgeInsets.symmetric(vertical: Space.sm),
                    itemExtent: _lineHeight,
                    itemCount: _lines.length,
                    itemBuilder: (context, i) {
                      final raw = _lines[i];
                      final line = raw.length > _maxRenderedChars ? '${raw.substring(0, _maxRenderedChars)}…' : raw;
                      final isError = _errors.contains(i);
                      final isGroup = line.startsWith('▸ ');
                      final bg = i == currentLine
                          ? p.warning.withValues(alpha: 0.18)
                          : isError
                          ? p.danger.withValues(alpha: 0.08)
                          : null;
                      final color = isError ? p.danger : isGroup ? p.accent : p.text;
                      return Container(
                        color: bg,
                        padding: const EdgeInsets.only(right: Space.xl),
                        child: Row(
                          children: [
                            SizedBox(
                              width: gutter,
                              child: Text(
                                '${i + 1}',
                                textAlign: TextAlign.right,
                                style: style.copyWith(color: p.textFaint),
                              ),
                            ),
                            const SizedBox(width: Space.md),
                            Expanded(
                              child: Text.rich(
                                _highlight(line, matchSet.contains(i) ? q : '', style.copyWith(color: color), p),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.clip,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  TextSpan _highlight(String line, String q, TextStyle style, SlashPalette p) {
    if (q.isEmpty) return TextSpan(text: line, style: style);
    final lower = line.toLowerCase();
    final spans = <TextSpan>[];
    var start = 0;
    while (true) {
      final at = lower.indexOf(q, start);
      if (at < 0) break;
      if (at > start) spans.add(TextSpan(text: line.substring(start, at)));
      spans.add(TextSpan(
        text: line.substring(at, at + q.length),
        style: TextStyle(backgroundColor: p.warning.withValues(alpha: 0.45), color: p.text),
      ));
      start = at + q.length;
    }
    if (start < line.length) spans.add(TextSpan(text: line.substring(start)));
    return TextSpan(style: style, children: spans);
  }
}
