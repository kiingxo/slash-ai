import 'package:flutter/material.dart';

import '../../design/design.dart';
import 'code_logic.dart';
import 'code_session.dart';
import 'editor_widgets.dart';

/// Horizontal tabs for open files (wide layouts).
class EditorTabs extends StatelessWidget {
  const EditorTabs({super.key, required this.session, required this.onClose});

  final CodeSession session;
  final void Function(OpenDoc doc) onClose;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      height: 38,
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final d in session.docs)
            _Tab(
              doc: d,
              active: d == session.active,
              onTap: () => session.activate(d.path),
              onClose: () => onClose(d),
            ),
        ],
      ),
    );
  }
}

class _Tab extends StatefulWidget {
  const _Tab({required this.doc, required this.active, required this.onTap, required this.onClose});

  final OpenDoc doc;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  State<_Tab> createState() => _TabState();
}

class _TabState extends State<_Tab> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final visual = fileVisual(widget.doc.path);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTertiaryTapUp: (_) => widget.onClose(),
        child: InkWell(
          onTap: widget.onTap,
          child: Container(
            padding: const EdgeInsets.only(left: Space.md, right: Space.xs),
            decoration: BoxDecoration(
              color: widget.active ? p.canvas : null,
              border: Border(
                right: BorderSide(color: p.border),
                top: BorderSide(color: widget.active ? p.accent : Colors.transparent, width: 2),
              ),
            ),
            child: Row(
              children: [
                Icon(visual.icon, size: 15, color: visual.color ?? p.textMuted),
                const SizedBox(width: 6),
                Text(
                  fileName(widget.doc.path),
                  style: TextStyle(
                    fontSize: 13,
                    color: widget.active ? p.text : p.textMuted,
                    fontWeight: widget.active ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                const SizedBox(width: 2),
                SizedBox.square(
                  dimension: 26,
                  child: !widget.doc.dirty || _hover
                      ? IconButton(
                          tooltip: 'Close',
                          padding: EdgeInsets.zero,
                          iconSize: 15,
                          onPressed: widget.onClose,
                          icon: Icon(Icons.close_rounded, color: p.textFaint),
                        )
                      : Center(child: _DirtyDot(color: p.text)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DirtyDot extends StatelessWidget {
  const _DirtyDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 8,
    height: 8,
    decoration: BoxDecoration(shape: BoxShape.circle, color: color),
  );
}

/// Open-files switcher for compact layouts.
class OpenFilesButton extends StatelessWidget {
  const OpenFilesButton({super.key, required this.session, required this.onClose});

  final CodeSession session;
  final void Function(OpenDoc doc) onClose;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final active = session.active;
    if (active == null) return const SizedBox.shrink();
    final visual = fileVisual(active.path);
    return PopupMenuButton<OpenDoc>(
      tooltip: 'Open files',
      onSelected: (d) => session.activate(d.path),
      position: PopupMenuPosition.under,
      itemBuilder: (context) => [
        for (final d in session.docs)
          PopupMenuItem(
            value: d,
            height: 44,
            child: Row(
              children: [
                Icon(fileVisual(d.path).icon, size: 17, color: fileVisual(d.path).color ?? p.textMuted),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        fileName(d.path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: d == active ? FontWeight.w700 : FontWeight.w500, fontSize: 14),
                      ),
                      if (dirName(d.path).isNotEmpty)
                        Text(dirName(d.path), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: p.textFaint)),
                    ],
                  ),
                ),
                if (d.dirty) _DirtyDot(color: p.warning),
                IconButton(
                  tooltip: 'Close',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: () {
                    Navigator.pop(context);
                    onClose(d);
                  },
                  icon: Icon(Icons.close_rounded, color: p.textFaint),
                ),
              ],
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(visual.icon, size: 16, color: visual.color ?? p.textMuted),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                fileName(active.path),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
              ),
            ),
            if (active.dirty) ...[const SizedBox(width: 6), _DirtyDot(color: p.warning)],
            const SizedBox(width: 4),
            Text('${session.docs.length}', style: TextStyle(fontSize: 12, color: p.textFaint)),
            Icon(Icons.arrow_drop_down_rounded, color: p.textFaint),
          ],
        ),
      ),
    );
  }
}

/// `lib › features › code_page.dart`; tapping a folder reveals it.
class Breadcrumb extends StatelessWidget {
  const Breadcrumb({super.key, required this.path, this.onFolder});

  final String path;
  final void Function(String dir)? onFolder;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final parts = path.split('/');
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(
        children: [
          for (var i = 0; i < parts.length; i++) ...[
            if (i > 0) Icon(Icons.chevron_right_rounded, size: 15, color: p.textFaint),
            if (i < parts.length - 1)
              InkWell(
                borderRadius: const BorderRadius.all(Radii.sm),
                onTap: onFolder == null ? null : () => onFolder!(parts.take(i + 1).join('/')),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
                  child: Text(parts[i], style: TextStyle(fontSize: 12.5, color: p.textMuted)),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
                child: Text(parts[i], style: TextStyle(fontSize: 12.5, color: p.text, fontWeight: FontWeight.w600)),
              ),
          ],
        ],
      ),
    );
  }
}

/// Primary "Stage" action; enabled while the buffer differs from what's staged.
class StageButton extends StatelessWidget {
  const StageButton({super.key, required this.doc, required this.onStage, this.dense = false});

  final OpenDoc? doc;
  final VoidCallback onStage;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final enabled = doc != null && doc!.editable && doc!.dirty;
    return Tooltip(
      message: enabled ? 'Stage this file for the next commit (⌘S)' : 'No unstaged edits',
      child: FilledButton.icon(
        onPressed: enabled ? onStage : null,
        style: FilledButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.symmetric(horizontal: dense ? 12 : 14),
        ),
        icon: const Icon(Icons.playlist_add_check_rounded, size: 18),
        label: const Text('Stage'),
      ),
    );
  }
}

/// Everything below the tabs for the active file: notices, diff or editor.
class EditorBody extends StatelessWidget {
  const EditorBody({
    super.key,
    required this.doc,
    required this.focusNode,
    required this.toolbar,
    required this.showDiff,
    required this.wordWrap,
    required this.compact,
    required this.onStage,
    required this.onRetry,
    required this.onRestore,
  });

  final OpenDoc doc;
  final FocusNode focusNode;
  final EditorSelectionToolbar toolbar;
  final bool showDiff;
  final bool wordWrap;
  final bool compact;
  final VoidCallback onStage;
  final VoidCallback onRetry;
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    String kb(int? bytes) => bytes == null ? '' : ' (${(bytes / 1024).toStringAsFixed(0)} KB)';
    switch (doc.state) {
      case DocState.loading:
        return const LoadingState(label: 'Opening file…');
      case DocState.error:
        return ErrorState(error: doc.error ?? 'Could not open file', onRetry: onRetry);
      case DocState.binary:
        return EmptyState(
          icon: Icons.image_outlined,
          title: 'Binary file',
          message: '${fileName(doc.path)}${kb(doc.size)} can\'t be edited as text here.',
        );
      case DocState.tooLarge:
        return EmptyState(
          icon: Icons.data_usage_rounded,
          title: 'File too large',
          message: '${fileName(doc.path)}${kb(doc.size)} is over ${kMaxEditableBytes ~/ 1024} KB. '
              'Ask the agent to change it instead.',
        );
      case DocState.missing:
        return const EmptyState(
          icon: Icons.search_off_rounded,
          title: 'File not found',
          message: 'It may have been moved or deleted on this branch.',
        );
      case DocState.deleted:
        return EmptyState(
          icon: Icons.delete_outline_rounded,
          title: 'Staged for deletion',
          message: '${fileName(doc.path)} will be removed in the next commit.',
          action: OutlinedButton.icon(
            onPressed: onRestore,
            icon: const Icon(Icons.undo_rounded, size: 18),
            label: const Text('Restore file'),
          ),
        );
      case DocState.ready:
        break;
    }
    if (showDiff) {
      return ColoredBox(
        color: p.canvas,
        child: ListenableBuilder(
          listenable: doc.controller!,
          builder: (context, _) {
            final after = doc.controller!.text;
            if ((doc.original ?? '') == after) {
              return const EmptyState(
                icon: Icons.check_circle_outline_rounded,
                title: 'No changes',
                message: 'This file matches the branch.',
              );
            }
            return SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: Space.xxl),
              child: DiffView.compare(before: doc.original ?? '', after: after),
            );
          },
        ),
      );
    }
    return DocEditor(
      key: ObjectKey(doc.controller),
      doc: doc,
      focusNode: focusNode,
      toolbar: toolbar,
      onStage: onStage,
      wordWrap: wordWrap,
      compact: compact,
    );
  }
}

/// Switches the active file between editor and diff.
class DiffToggle extends StatelessWidget {
  const DiffToggle({super.key, required this.on, required this.onTap});

  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return IconButton(
      tooltip: on ? 'Back to editor' : 'Show diff',
      isSelected: on,
      onPressed: onTap,
      style: IconButton.styleFrom(backgroundColor: on ? p.accentSoft : null),
      icon: Icon(Icons.difference_outlined, size: 20, color: on ? p.accent : null),
    );
  }
}

/// Placeholder for the editor area when nothing is open.
class EditorWelcome extends StatelessWidget {
  const EditorWelcome({super.key, required this.onQuickOpen, required this.onNewFile});

  final VoidCallback onQuickOpen;
  final VoidCallback onNewFile;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: context.palette.canvas,
      child: EmptyState(
        icon: Icons.code_rounded,
        title: 'Open a file',
        message: 'Pick a file from the explorer, or jump straight to one. '
            'Edits are staged and ship together from Changes.',
        action: Wrap(
          spacing: Space.sm,
          runSpacing: Space.sm,
          alignment: WrapAlignment.center,
          children: [
            FilledButton.icon(
              onPressed: onQuickOpen,
              icon: const Icon(Icons.search_rounded, size: 18),
              label: const Text('Go to file'),
            ),
            OutlinedButton.icon(
              onPressed: onNewFile,
              icon: const Icon(Icons.note_add_outlined, size: 18),
              label: const Text('New file'),
            ),
          ],
        ),
      ),
    );
  }
}
