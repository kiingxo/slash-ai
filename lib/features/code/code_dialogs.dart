import 'package:flutter/material.dart';

import '../../design/design.dart';
import 'code_logic.dart';

/// Asks for a new file path, pre-filled with [dir]. Returns the normalised
/// path, or null when cancelled.
Future<String?> promptNewFile(
  BuildContext context, {
  required String dir,
  required FileTree tree,
  required Set<String> files,
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _NewFileDialog(dir: dir, tree: tree, files: files),
  );
}

class _NewFileDialog extends StatefulWidget {
  const _NewFileDialog({required this.dir, required this.tree, required this.files});

  final String dir;
  final FileTree tree;
  final Set<String> files;

  @override
  State<_NewFileDialog> createState() => _NewFileDialogState();
}

class _NewFileDialogState extends State<_NewFileDialog> {
  late final _input = TextEditingController(text: widget.dir.isEmpty ? '' : '${widget.dir}/');
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    final path = normalizeNewPath(_input.text);
    final error = validateNewPath(path, widget.tree, widget.files);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, path);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: const Text('New file'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _input,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              style: SlashTheme.mono(size: 14, color: p.text),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                hintText: 'lib/src/new_file.dart',
                errorText: _error,
              ),
            ),
            const SizedBox(height: Space.md),
            Text(
              'The file is staged with your other changes and ships with the next commit.',
              style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.4),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: p.textMuted)),
        ),
        FilledButton(onPressed: _submit, child: const Text('Create')),
      ],
    );
  }
}

/// Drag handle between the explorer and the editor.
class PaneResizer extends StatefulWidget {
  const PaneResizer({super.key, required this.onDrag});

  final void Function(double dx) onDrag;

  @override
  State<PaneResizer> createState() => _PaneResizerState();
}

class _PaneResizerState extends State<PaneResizer> {
  bool _active = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _active = true),
      onExit: (_) => setState(() => _active = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
        child: SizedBox(
          width: 7,
          child: Center(
            child: AnimatedContainer(
              duration: Motion.fast,
              width: _active ? 3 : 1,
              color: _active ? p.accent.withValues(alpha: 0.6) : p.border,
            ),
          ),
        ),
      ),
    );
  }
}
