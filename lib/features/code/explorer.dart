import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../github/models.dart';
import '../changes/changes_state.dart';
import 'code_logic.dart';
import 'code_session.dart';

/// Which directories are expanded in the explorer; owned by the page so
/// opening a file elsewhere can reveal it.
class ExplorerState extends ChangeNotifier {
  final Set<String> expanded = {};

  void toggle(String dir) {
    if (!expanded.remove(dir)) expanded.add(dir);
    notifyListeners();
  }

  void reveal(String path) {
    final before = expanded.length;
    expanded.addAll(ancestorDirs(path));
    if (expanded.length != before) notifyListeners();
  }

  void expand(String dir) {
    expanded
      ..add(dir)
      ..addAll(ancestorDirs(dir));
    notifyListeners();
  }

  void collapseAll() {
    expanded.clear();
    notifyListeners();
  }
}

/// Callbacks the explorer needs from the page.
class ExplorerActions {
  const ExplorerActions({
    required this.open,
    required this.quickOpen,
    required this.newFile,
    required this.delete,
    required this.revert,
  });

  final void Function(String path) open;
  final VoidCallback quickOpen;
  final void Function(String dir) newFile;
  final void Function(String path) delete;
  final void Function(String path) revert;
}

Color stageColor(SlashPalette p, StageStatus s) => switch (s) {
  StageStatus.modified => p.warning,
  StageStatus.added => p.success,
  StageStatus.deleted => p.danger,
};

String stageLetter(StageStatus s) => switch (s) {
  StageStatus.modified => 'M',
  StageStatus.added => 'A',
  StageStatus.deleted => 'D',
};

/// Repository file tree with staged markers and recent files.
class Explorer extends ConsumerStatefulWidget {
  const Explorer({
    super.key,
    required this.state,
    required this.actions,
    this.activePath,
    this.touch = false,
  });

  final ExplorerState state;
  final ExplorerActions actions;
  final String? activePath;

  /// Larger rows for touch screens.
  final bool touch;

  @override
  ConsumerState<Explorer> createState() => _ExplorerState();
}

class _ExplorerState extends ConsumerState<Explorer> {
  FileTree? _tree;
  Object? _treeKey;

  FileTree _index(RepoTree tree, Iterable<String> added) {
    final key = Object.hash(identityHashCode(tree), Object.hashAll(added));
    if (_tree == null || key != _treeKey) {
      _tree = FileTree(explorerPaths(tree.files.map((f) => f.path), added));
      _treeKey = key;
    }
    return _tree!;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    ref.watch(changesProvider);
    final changeset = ref.watch(changesetProvider);
    final treeAsync = ref.watch(codeTreeProvider);
    final recent = ref.watch(recentFilesProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.xs, Space.xs),
          child: Row(
            children: [
              Expanded(child: _QuickOpenBar(onTap: widget.actions.quickOpen, showKbd: !widget.touch)),
              IconButton(
                tooltip: 'New file',
                visualDensity: VisualDensity.compact,
                onPressed: () => widget.actions.newFile(widget.activePath == null ? '' : dirName(widget.activePath!)),
                icon: const Icon(Icons.note_add_outlined, size: 20),
              ),
              IconButton(
                tooltip: 'Collapse folders',
                visualDensity: VisualDensity.compact,
                onPressed: widget.state.collapseAll,
                icon: const Icon(Icons.unfold_less_rounded, size: 20),
              ),
              IconButton(
                tooltip: 'Refresh',
                visualDensity: VisualDensity.compact,
                onPressed: () => ref.invalidate(repoContextProvider),
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
            ],
          ),
        ),
        Expanded(
          child: AsyncView(
            value: treeAsync,
            onRetry: () => ref.invalidate(repoContextProvider),
            loading: const Padding(padding: EdgeInsets.all(Space.md), child: SkeletonList(count: 10, height: 26)),
            data: (tree) {
              if (tree == null) return const SizedBox.shrink();
              final index = _index(tree, changeset.addedPaths);
              final statuses = stageStatuses(changeset.changes);
              final dirty = dirsWithChanges(statuses.keys);
              return ListenableBuilder(
                listenable: widget.state,
                builder: (context, _) {
                  final rows = index.flatten(widget.state.expanded);
                  final recents = recent.where((r) => r != widget.activePath).take(4).toList();
                  if (rows.isEmpty) {
                    return const EmptyState(
                      icon: Icons.folder_off_outlined,
                      title: 'Empty repository',
                      message: 'Create a file to get started.',
                    );
                  }
                  return Scrollbar(
                    child: CustomScrollView(
                      slivers: [
                        if (recents.isNotEmpty) ...[
                          const SliverToBoxAdapter(
                            child: SectionHeader('Recent', padding: EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xs)),
                          ),
                          SliverList.builder(
                            itemCount: recents.length,
                            itemBuilder: (context, i) => _FileTile(
                              path: recents[i],
                              label: fileName(recents[i]),
                              detail: dirName(recents[i]),
                              depth: 0,
                              touch: widget.touch,
                              status: statuses[recents[i]],
                              onTap: () => widget.actions.open(recents[i]),
                              onMenu: (pos) => _menu(recents[i], false, statuses[recents[i]], pos),
                            ),
                          ),
                          const SliverToBoxAdapter(
                            child: SectionHeader('Files', padding: EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.xs)),
                          ),
                        ],
                        SliverList.builder(
                          itemCount: rows.length,
                          itemBuilder: (context, i) {
                            final row = rows[i];
                            if (row.isDir) {
                              return _DirTile(
                                row: row,
                                expanded: widget.state.expanded.contains(row.path),
                                hasChanges: dirty.contains(row.path),
                                touch: widget.touch,
                                onTap: () => widget.state.toggle(row.path),
                                onMenu: (pos) => _menu(row.path, true, null, pos),
                              );
                            }
                            return _FileTile(
                              path: row.path,
                              label: row.name,
                              depth: row.depth,
                              touch: widget.touch,
                              active: row.path == widget.activePath,
                              status: statuses[row.path],
                              onTap: () => widget.actions.open(row.path),
                              onMenu: (pos) => _menu(row.path, false, statuses[row.path], pos),
                            );
                          },
                        ),
                        if (tree.truncated)
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: const EdgeInsets.all(Space.lg),
                              child: Text(
                                'GitHub truncated this tree. Some files may be missing here.',
                                style: TextStyle(color: p.textFaint, fontSize: 12),
                              ),
                            ),
                          ),
                        const SliverToBoxAdapter(child: SizedBox(height: Space.xl)),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Future<void> _menu(String path, bool isDir, StageStatus? status, Offset? position) async {
    final items = <MenuAction>[
      if (!isDir && status != StageStatus.deleted) MenuAction('Open', Icons.open_in_new_rounded, () => widget.actions.open(path)),
      if (isDir) MenuAction('New file here', Icons.note_add_outlined, () => widget.actions.newFile(path)),
      MenuAction('Copy path', Icons.content_copy_rounded, () => copyToClipboard(context, path, label: 'Path copied')),
      if (status != null)
        MenuAction(
          status == StageStatus.deleted ? 'Restore file' : 'Discard staged changes',
          Icons.undo_rounded,
          () => widget.actions.revert(path),
        ),
      if (!isDir && status != StageStatus.deleted)
        MenuAction('Delete', Icons.delete_outline_rounded, () => widget.actions.delete(path), danger: true),
    ];
    final picked = await showActionMenu(context, title: path, items: items, position: position);
    picked?.run();
  }
}

class MenuAction {
  const MenuAction(this.label, this.icon, this.run, {this.danger = false});

  final String label;
  final IconData icon;
  final VoidCallback run;
  final bool danger;
}

/// Popup menu at [position] on pointer devices, bottom sheet otherwise.
Future<MenuAction?> showActionMenu(
  BuildContext context, {
  required String title,
  required List<MenuAction> items,
  Offset? position,
}) {
  final p = context.palette;
  if (position != null && !context.isCompact) {
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    return showMenu<MenuAction>(
      context: context,
      position: RelativeRect.fromRect(position & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        for (final item in items)
          PopupMenuItem(
            value: item,
            height: 38,
            child: Row(
              children: [
                Icon(item.icon, size: 17, color: item.danger ? p.danger : p.textMuted),
                const SizedBox(width: Space.md),
                Text(item.label, style: TextStyle(color: item.danger ? p.danger : p.text, fontSize: 13.5)),
              ],
            ),
          ),
      ],
    );
  }
  return showModalBottomSheet<MenuAction>(
    context: context,
    useRootNavigator: true,
    useSafeArea: true,
    builder: (context) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.xl, Space.lg, Space.xl, Space.sm),
            child: Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: SlashTheme.mono(size: 12.5, color: p.textMuted),
            ),
          ),
          for (final item in items)
            ListTile(
              leading: Icon(item.icon, color: item.danger ? p.danger : p.textMuted),
              title: Text(item.label, style: TextStyle(color: item.danger ? p.danger : null)),
              onTap: () => Navigator.pop(context, item),
            ),
          const SizedBox(height: Space.sm),
        ],
      ),
    ),
  );
}

class _QuickOpenBar extends StatelessWidget {
  const _QuickOpenBar({required this.onTap, required this.showKbd});

  final VoidCallback onTap;
  final bool showKbd;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      onTap: onTap,
      radius: Radii.md,
      color: p.raised,
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 9),
      child: Row(
        children: [
          Icon(Icons.search_rounded, size: 18, color: p.textFaint),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Text('Go to file…', style: TextStyle(color: p.textMuted, fontSize: 13.5), maxLines: 1),
          ),
          if (showKbd) const Kbd('⌘P'),
        ],
      ),
    );
  }
}

const _indent = 14.0;

class _RowShell extends StatelessWidget {
  const _RowShell({
    required this.depth,
    required this.touch,
    required this.onTap,
    required this.onMenu,
    required this.child,
    this.active = false,
  });

  final int depth;
  final bool touch;
  final bool active;
  final VoidCallback onTap;
  final void Function(Offset? position) onMenu;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.sm),
      child: Material(
        color: active ? p.accentSoft : Colors.transparent,
        borderRadius: const BorderRadius.all(Radii.sm),
        child: InkWell(
          borderRadius: const BorderRadius.all(Radii.sm),
          hoverColor: p.raised,
          onTap: onTap,
          onLongPress: () => onMenu(null),
          onSecondaryTapUp: (d) => onMenu(d.globalPosition),
          child: SizedBox(
            height: touch ? 40 : 28,
            child: Padding(
              padding: EdgeInsets.only(left: Space.sm + depth * _indent, right: Space.sm),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

class _DirTile extends StatelessWidget {
  const _DirTile({
    required this.row,
    required this.expanded,
    required this.hasChanges,
    required this.touch,
    required this.onTap,
    required this.onMenu,
  });

  final TreeRow row;
  final bool expanded;
  final bool hasChanges;
  final bool touch;
  final VoidCallback onTap;
  final void Function(Offset?) onMenu;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return _RowShell(
      depth: row.depth,
      touch: touch,
      onTap: onTap,
      onMenu: onMenu,
      child: Row(
        children: [
          AnimatedRotation(
            turns: expanded ? 0.25 : 0,
            duration: Motion.fast,
            child: Icon(Icons.chevron_right_rounded, size: 18, color: p.textFaint),
          ),
          const SizedBox(width: 2),
          Icon(expanded ? Icons.folder_open_rounded : Icons.folder_rounded, size: 17, color: p.accent.withValues(alpha: 0.85)),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Text(
              row.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, color: hasChanges ? p.text : p.textMuted, fontWeight: FontWeight.w500),
            ),
          ),
          if (hasChanges)
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(shape: BoxShape.circle, color: p.warning.withValues(alpha: 0.7)),
            ),
        ],
      ),
    );
  }
}

class _FileTile extends StatelessWidget {
  const _FileTile({
    required this.path,
    required this.label,
    required this.depth,
    required this.touch,
    required this.onTap,
    required this.onMenu,
    this.detail,
    this.status,
    this.active = false,
  });

  final String path;
  final String label;
  final String? detail;
  final int depth;
  final bool touch;
  final bool active;
  final StageStatus? status;
  final VoidCallback onTap;
  final void Function(Offset?) onMenu;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final visual = fileVisual(path);
    final deleted = status == StageStatus.deleted;
    final tint = status == null ? null : stageColor(p, status!);
    return _RowShell(
      depth: depth,
      touch: touch,
      active: active,
      onTap: onTap,
      onMenu: onMenu,
      child: Row(
        children: [
          const SizedBox(width: 20),
          Icon(visual.icon, size: 16, color: (visual.color ?? p.textMuted).withValues(alpha: deleted ? 0.4 : 1)),
          const SizedBox(width: Space.sm),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                color: tint ?? (active ? p.text : p.textMuted),
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                decoration: deleted ? TextDecoration.lineThrough : null,
                decorationColor: tint,
              ),
            ),
          ),
          if (detail != null && detail!.isNotEmpty) ...[
            const SizedBox(width: Space.sm),
            Expanded(
              child: Text(
                detail!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: p.textFaint),
              ),
            ),
          ] else
            const Spacer(),
          if (status != null)
            Text(
              stageLetter(status!),
              style: SlashTheme.mono(size: 11.5, color: tint, weight: FontWeight.w700),
            ),
        ],
      ),
    );
  }
}
