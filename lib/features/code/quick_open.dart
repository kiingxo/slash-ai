import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../changes/changes_state.dart';
import 'code_logic.dart';
import 'code_session.dart';

/// Fuzzy "Go to file" over every path in the workspace. Returns the chosen
/// path.
Future<String?> showQuickOpen(BuildContext context) {
  return showGeneralDialog<String>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.black54,
    transitionDuration: Motion.fast,
    pageBuilder: (_, _, _) => const _QuickOpen(),
    transitionBuilder: (context, anim, _, child) => FadeTransition(
      opacity: anim,
      child: SlideTransition(
        position: Tween(begin: const Offset(0, -0.02), end: Offset.zero).animate(anim),
        child: child,
      ),
    ),
  );
}

class _QuickOpen extends ConsumerStatefulWidget {
  const _QuickOpen();

  @override
  ConsumerState<_QuickOpen> createState() => _QuickOpenState();
}

class _QuickOpenState extends ConsumerState<_QuickOpen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  late final Future<List<String>> _paths = ref.read(repoContextProvider)?.paths() ?? Future.value(const []);
  int _selected = 0;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<PathHit> _hits(List<String> paths) {
    final q = _input.text.trim();
    if (q.isEmpty) {
      final recent = ref.read(recentFilesProvider).where(paths.contains);
      return rankPaths('', {...recent, ...paths});
    }
    return rankPaths(q, paths);
  }

  KeyEventResult _onKey(KeyEvent e, int count) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() => _selected = count == 0 ? 0 : (_selected + 1) % count);
      _reveal();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() => _selected = count == 0 ? 0 : (_selected - 1 + count) % count);
      _reveal();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.pop(context);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _reveal() {
    if (!_scroll.hasClients) return;
    const rowHeight = 52.0;
    final top = _selected * rowHeight;
    final pos = _scroll.position;
    if (top < pos.pixels) {
      _scroll.jumpTo(top);
    } else if (top + rowHeight > pos.pixels + pos.viewportDimension) {
      _scroll.jumpTo(top + rowHeight - pos.viewportDimension);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final compact = context.isCompact;
    final recent = ref.watch(recentFilesProvider).toSet();
    return Align(
      alignment: compact ? Alignment.topCenter : const Alignment(0, -0.55),
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(compact ? Space.sm : Space.xl),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640, maxHeight: 520),
            child: Material(
              color: p.overlay,
              elevation: 24,
              shadowColor: Colors.black,
              shape: RoundedRectangleBorder(
                borderRadius: const BorderRadius.all(Radii.xl),
                side: BorderSide(color: p.borderStrong),
              ),
              clipBehavior: Clip.antiAlias,
              child: FutureBuilder<List<String>>(
                future: _paths,
                builder: (context, snap) {
                  final paths = snap.data ?? const <String>[];
                  final hits = _hits(paths);
                  final selected = hits.isEmpty ? 0 : _selected.clamp(0, hits.length - 1);
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Focus(
                        onKeyEvent: (_, e) => _onKey(e, hits.length),
                        child: TextField(
                          controller: _input,
                          autofocus: true,
                          autocorrect: false,
                          enableSuggestions: false,
                          style: const TextStyle(fontSize: 16),
                          textInputAction: TextInputAction.go,
                          onChanged: (_) => setState(() => _selected = 0),
                          onSubmitted: (_) {
                            if (hits.isNotEmpty) Navigator.pop(context, hits[selected].path);
                          },
                          decoration: InputDecoration(
                            hintText: 'Go to file…',
                            filled: false,
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            contentPadding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: 18),
                            prefixIcon: Padding(
                              padding: const EdgeInsets.only(left: Space.lg, right: Space.sm),
                              child: Icon(Icons.search_rounded, color: p.accent),
                            ),
                            prefixIconConstraints: const BoxConstraints(),
                            suffixIcon: compact
                                ? IconButton(
                                    icon: const Icon(Icons.close_rounded),
                                    onPressed: () => Navigator.pop(context),
                                  )
                                : const Padding(padding: EdgeInsets.all(14), child: Kbd('esc')),
                          ),
                        ),
                      ),
                      Divider(color: p.border),
                      Flexible(
                        child: switch (snap) {
                          AsyncSnapshot(hasError: true, :final error) => Padding(
                            padding: const EdgeInsets.all(Space.xl),
                            child: Text('$error', style: TextStyle(color: p.danger)),
                          ),
                          AsyncSnapshot(hasData: false) => const Padding(
                            padding: EdgeInsets.all(Space.xl),
                            child: LoadingState(label: 'Indexing files…'),
                          ),
                          _ when hits.isEmpty => Padding(
                            padding: const EdgeInsets.all(Space.xl),
                            child: Text('No matching files', style: TextStyle(color: p.textMuted)),
                          ),
                          _ => ListView.builder(
                            controller: _scroll,
                            shrinkWrap: true,
                            padding: const EdgeInsets.all(Space.sm),
                            itemExtent: 52,
                            itemCount: hits.length,
                            itemBuilder: (context, i) => _HitRow(
                              hit: hits[i],
                              selected: i == selected,
                              recent: _input.text.trim().isEmpty && recent.contains(hits[i].path),
                              onHover: () => setState(() => _selected = i),
                              onTap: () => Navigator.pop(context, hits[i].path),
                            ),
                          ),
                        },
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HitRow extends StatelessWidget {
  const _HitRow({
    required this.hit,
    required this.selected,
    required this.recent,
    required this.onHover,
    required this.onTap,
  });

  final PathHit hit;
  final bool selected;
  final bool recent;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final visual = fileVisual(hit.path);
    final name = fileName(hit.path);
    final dir = dirName(hit.path);
    final nameStart = hit.path.length - name.length;
    final marks = hit.positions.toSet();

    List<TextSpan> spans(int from, int to, TextStyle base) => [
      for (var i = from; i < to; i++)
        TextSpan(
          text: hit.path[i],
          style: marks.contains(i) ? base.copyWith(color: p.accent, fontWeight: FontWeight.w700) : base,
        ),
    ];

    return MouseRegion(
      onEnter: (_) => onHover(),
      child: Material(
        color: selected ? p.accentSoft : Colors.transparent,
        borderRadius: const BorderRadius.all(Radii.md),
        child: InkWell(
          borderRadius: const BorderRadius.all(Radii.md),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Row(
              children: [
                Icon(visual.icon, size: 18, color: visual.color ?? p.textMuted),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text.rich(
                        TextSpan(children: spans(nameStart, hit.path.length, TextStyle(color: p.text, fontWeight: FontWeight.w600))),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (dir.isNotEmpty)
                        Text.rich(
                          TextSpan(children: spans(0, dir.length, TextStyle(color: p.textMuted, fontSize: 12))),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                if (recent) Icon(Icons.history_rounded, size: 16, color: p.textFaint),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
