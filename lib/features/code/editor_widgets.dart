import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:re_editor/re_editor.dart';

import '../../design/design.dart';
import 'code_session.dart';
import 'editor_theme.dart';

bool get isTouchPlatform =>
    defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;

/// The syntax-highlighted editor for one open file.
class DocEditor extends StatelessWidget {
  const DocEditor({
    super.key,
    required this.doc,
    required this.focusNode,
    required this.toolbar,
    required this.onStage,
    this.wordWrap = false,
    this.compact = false,
  });

  final OpenDoc doc;
  final FocusNode focusNode;
  final SelectionToolbarController toolbar;
  final VoidCallback onStage;
  final bool wordWrap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final fontSize = compact ? 12.5 : 13.0;
    final p = context.palette;
    return CodeEditor(
      controller: doc.controller,
      findController: doc.find,
      focusNode: focusNode,
      autofocus: !isTouchPlatform,
      style: editorStyle(context, doc.language, fontSize: fontSize),
      wordWrap: wordWrap,
      padding: const EdgeInsets.fromLTRB(8, 8, 24, 96),
      indicatorBuilder: (context, editing, chunks, notifier) => editorGutter(
        context,
        editing,
        chunks,
        notifier,
        folding: !compact,
        fontSize: fontSize,
      ),
      leadingDivider: Container(width: 1, color: p.border),
      findBuilder: (context, controller, readOnly) => FindBar(controller: controller, readOnly: readOnly),
      toolbarController: toolbar,
      shortcutOverrideActions: {
        CodeShortcutSaveIntent: CallbackAction<CodeShortcutSaveIntent>(
          onInvoke: (_) {
            onStage();
            return null;
          },
        ),
      },
    );
  }
}

/// Find & replace bar styled for the app.
class FindBar extends StatelessWidget implements PreferredSizeWidget {
  const FindBar({super.key, required this.controller, required this.readOnly});

  final CodeFindController controller;
  final bool readOnly;

  static const _row = 46.0;

  @override
  Size get preferredSize => Size(
    double.infinity,
    controller.value == null ? 0 : (controller.value!.replaceMode ? _row * 2 : _row) + 1,
  );

  @override
  Widget build(BuildContext context) {
    final value = controller.value;
    if (value == null) return const SizedBox.shrink();
    final p = context.palette;
    final result = value.result;
    final count = result == null
        ? (value.option.pattern.isEmpty ? '' : 'No results')
        : '${result.index + 1} of ${result.matches.length}';
    return CodeEditorTapRegion(
      child: Container(
        height: preferredSize.height,
        decoration: BoxDecoration(
          color: p.surface,
          border: Border(bottom: BorderSide(color: p.border)),
        ),
        child: Column(
          children: [
            SizedBox(
              height: _row,
              child: Row(
                children: [
                  if (!readOnly)
                    _FindIcon(
                      icon: value.replaceMode ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      tooltip: 'Toggle replace',
                      onPressed: controller.toggleMode,
                    )
                  else
                    const SizedBox(width: Space.sm),
                  Expanded(
                    child: _FindField(
                      controller: controller.findInputController,
                      focusNode: controller.findInputFocusNode,
                      hint: 'Find',
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _Toggle(label: 'Aa', on: value.option.caseSensitive, onTap: controller.toggleCaseSensitive),
                          _Toggle(label: '.*', on: value.option.regex, onTap: controller.toggleRegex),
                        ],
                      ),
                    ),
                  ),
                  if (count.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                      child: Text(count, style: TextStyle(fontSize: 12, color: p.textMuted)),
                    ),
                  _FindIcon(icon: Icons.keyboard_arrow_up_rounded, tooltip: 'Previous', onPressed: result == null ? null : controller.previousMatch),
                  _FindIcon(icon: Icons.keyboard_arrow_down_rounded, tooltip: 'Next', onPressed: result == null ? null : controller.nextMatch),
                  _FindIcon(icon: Icons.close_rounded, tooltip: 'Close', onPressed: controller.close),
                  const SizedBox(width: Space.xs),
                ],
              ),
            ),
            if (value.replaceMode)
              SizedBox(
                height: _row,
                child: Row(
                  children: [
                    const SizedBox(width: 40),
                    Expanded(
                      child: _FindField(
                        controller: controller.replaceInputController,
                        focusNode: controller.replaceInputFocusNode,
                        hint: 'Replace',
                      ),
                    ),
                    const SizedBox(width: Space.xs),
                    _FindIcon(icon: Icons.find_replace_rounded, tooltip: 'Replace', onPressed: result == null ? null : controller.replaceMatch),
                    _FindIcon(icon: Icons.done_all_rounded, tooltip: 'Replace all', onPressed: result == null ? null : controller.replaceAllMatches),
                    const SizedBox(width: Space.xs),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _FindField extends StatelessWidget {
  const _FindField({required this.controller, required this.focusNode, required this.hint, this.trailing});

  final TextEditingController controller;
  final FocusNode focusNode;
  final String hint;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return SizedBox(
      height: 34,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        autocorrect: false,
        enableSuggestions: false,
        style: SlashTheme.mono(size: 13, color: p.text),
        decoration: InputDecoration(
          hintText: hint,
          isDense: true,
          filled: true,
          fillColor: p.canvas,
          contentPadding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 8),
          suffixIcon: trailing,
          suffixIconConstraints: const BoxConstraints(),
          border: OutlineInputBorder(borderRadius: const BorderRadius.all(Radii.sm), borderSide: BorderSide(color: p.border)),
          enabledBorder: OutlineInputBorder(borderRadius: const BorderRadius.all(Radii.sm), borderSide: BorderSide(color: p.border)),
          focusedBorder: OutlineInputBorder(borderRadius: const BorderRadius.all(Radii.sm), borderSide: BorderSide(color: p.accent)),
        ),
      ),
    );
  }
}

class _Toggle extends StatelessWidget {
  const _Toggle({required this.label, required this.on, required this.onTap});

  final String label;
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        margin: const EdgeInsets.only(right: 4),
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        decoration: BoxDecoration(
          color: on ? p.accentSoft : null,
          borderRadius: const BorderRadius.all(Radius.circular(4)),
        ),
        child: Text(label, style: SlashTheme.mono(size: 12, color: on ? p.accent : p.textFaint, weight: FontWeight.w600)),
      ),
    );
  }
}

class _FindIcon extends StatelessWidget {
  const _FindIcon({required this.icon, required this.tooltip, required this.onPressed});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    icon: Icon(icon, size: 19),
    tooltip: tooltip,
    onPressed: onPressed,
    visualDensity: VisualDensity.compact,
    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
    padding: EdgeInsets.zero,
  );
}

/// Long-press menu on phones, right-click menu on desktop; both include
/// "Ask AI".
class EditorSelectionToolbar implements SelectionToolbarController {
  EditorSelectionToolbar({required this.onAskAi});

  final VoidCallback onAskAi;

  late final MobileSelectionToolbarController _mobile = MobileSelectionToolbarController(
    builder: ({required context, required anchors, required controller, required onDismiss, required onRefresh}) {
      void run(VoidCallback action) {
        action();
        onDismiss();
      }

      final hasSelection = !controller.selection.isCollapsed;
      return AdaptiveTextSelectionToolbar.buttonItems(
        anchors: anchors,
        buttonItems: [
          if (hasSelection) ContextMenuButtonItem(type: ContextMenuButtonType.cut, onPressed: () => run(controller.cut)),
          if (hasSelection) ContextMenuButtonItem(type: ContextMenuButtonType.copy, onPressed: () => run(controller.copy)),
          ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: () => run(controller.paste)),
          if (!controller.isAllSelected)
            ContextMenuButtonItem(type: ContextMenuButtonType.selectAll, onPressed: () {
              controller.selectAll();
              onRefresh();
            }),
          ContextMenuButtonItem(label: 'Ask AI', onPressed: () => run(onAskAi)),
        ],
      );
    },
  );

  @override
  void show({
    required BuildContext context,
    required CodeLineEditingController controller,
    required TextSelectionToolbarAnchors anchors,
    Rect? renderRect,
    required LayerLink layerLink,
    required ValueNotifier<bool> visibility,
  }) {
    if (renderRect != null) {
      _mobile.show(
        context: context,
        controller: controller,
        anchors: anchors,
        renderRect: renderRect,
        layerLink: layerLink,
        visibility: visibility,
      );
      return;
    }
    _showDesktopMenu(context, controller, anchors.primaryAnchor);
  }

  @override
  void hide(BuildContext context) => _mobile.hide(context);

  void _showDesktopMenu(BuildContext context, CodeLineEditingController controller, Offset at) {
    final p = context.palette;
    final hasSelection = !controller.selection.isCollapsed;
    PopupMenuItem<VoidCallback> item(String label, IconData icon, VoidCallback action, {bool enabled = true, String? kbd}) =>
        PopupMenuItem(
          value: action,
          enabled: enabled,
          height: 36,
          child: Row(
            children: [
              Icon(icon, size: 16, color: p.textMuted),
              const SizedBox(width: Space.md),
              Expanded(child: Text(label, style: const TextStyle(fontSize: 13.5))),
              if (kbd != null) Text(kbd, style: TextStyle(fontSize: 12, color: p.textFaint)),
            ],
          ),
        );
    showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromSize(at & const Size(1, 1), MediaQuery.sizeOf(context)),
      items: [
        item('Ask AI', Icons.auto_awesome_rounded, onAskAi),
        const PopupMenuDivider(),
        item('Cut', Icons.content_cut_rounded, controller.cut, enabled: hasSelection, kbd: '⌘X'),
        item('Copy', Icons.content_copy_rounded, controller.copy, enabled: hasSelection, kbd: '⌘C'),
        item('Paste', Icons.content_paste_rounded, controller.paste, kbd: '⌘V'),
        item('Select all', Icons.select_all_rounded, controller.selectAll, kbd: '⌘A'),
      ],
    ).then((action) => action?.call());
  }
}

/// Coding keys above the on-screen keyboard.
class KeyboardAccessory extends StatelessWidget {
  const KeyboardAccessory({super.key, required this.controller, required this.onAskAi, required this.onDone});

  final CodeLineEditingController controller;
  final VoidCallback onAskAi;
  final VoidCallback onDone;

  void _insert(String text) => controller.replaceSelection(text);

  void _pair(String open, String close) {
    final selected = controller.selectedText;
    controller.replaceSelection('$open$selected$close');
    if (selected.isEmpty) controller.moveCursor(AxisDirection.left);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final keys = <Widget>[
      _Key(label: 'tab', onTap: controller.applyIndent),
      _Key(label: '{ }', onTap: () => _pair('{', '}')),
      _Key(label: '( )', onTap: () => _pair('(', ')')),
      _Key(label: '[ ]', onTap: () => _pair('[', ']')),
      _Key(label: '" "', onTap: () => _pair('"', '"')),
      _Key(label: "' '", onTap: () => _pair("'", "'")),
      _Key(label: ';', onTap: () => _insert(';')),
      _Key(label: ':', onTap: () => _insert(':')),
      _Key(label: '=', onTap: () => _insert('=')),
      _Key(label: '<', onTap: () => _insert('<')),
      _Key(label: '>', onTap: () => _insert('>')),
      _Key(label: '/', onTap: () => _insert('/')),
      _Key(icon: Icons.keyboard_arrow_left_rounded, onTap: () => controller.moveCursor(AxisDirection.left), repeat: true),
      _Key(icon: Icons.keyboard_arrow_up_rounded, onTap: () => controller.moveCursor(AxisDirection.up), repeat: true),
      _Key(icon: Icons.keyboard_arrow_down_rounded, onTap: () => controller.moveCursor(AxisDirection.down), repeat: true),
      _Key(icon: Icons.keyboard_arrow_right_rounded, onTap: () => controller.moveCursor(AxisDirection.right), repeat: true),
    ];
    return CodeEditorTapRegion(
      child: Container(
        height: 46,
        decoration: BoxDecoration(
          color: p.surface,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: Space.xs),
                children: keys,
              ),
            ),
            Container(width: 1, height: 26, color: p.border),
            ValueListenableBuilder(
              valueListenable: controller,
              builder: (context, _, _) => _Key(icon: Icons.undo_rounded, onTap: controller.canUndo ? controller.undo : null),
            ),
            _Key(icon: Icons.auto_awesome_rounded, onTap: onAskAi, accent: true),
            _Key(icon: Icons.keyboard_hide_rounded, onTap: onDone),
            const SizedBox(width: Space.xs),
          ],
        ),
      ),
    );
  }
}

class _Key extends StatefulWidget {
  const _Key({this.label, this.icon, required this.onTap, this.repeat = false, this.accent = false});

  final String? label;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool repeat;
  final bool accent;

  @override
  State<_Key> createState() => _KeyState();
}

class _KeyState extends State<_Key> {
  bool _held = false;

  Future<void> _repeat() async {
    await Future<void>.delayed(const Duration(milliseconds: 380));
    while (_held && mounted) {
      widget.onTap?.call();
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final enabled = widget.onTap != null;
    final color = !enabled ? p.textFaint : (widget.accent ? p.accent : p.text);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
      child: Material(
        color: widget.accent ? p.accentSoft : p.raised,
        borderRadius: const BorderRadius.all(Radius.circular(7)),
        child: InkWell(
          canRequestFocus: false,
          borderRadius: const BorderRadius.all(Radius.circular(7)),
          onTap: widget.onTap,
          onLongPress: widget.repeat && enabled
              ? () {
                  _held = true;
                  _repeat();
                }
              : null,
          onTapCancel: () => _held = false,
          onHighlightChanged: (down) {
            if (!down) _held = false;
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 38),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Center(
                child: widget.icon != null
                    ? Icon(widget.icon, size: 18, color: color)
                    : Text(widget.label!, style: SlashTheme.mono(size: 13.5, color: color, weight: FontWeight.w600)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
