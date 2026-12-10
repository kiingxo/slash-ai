import 'package:flutter/material.dart';

import '../theme.dart';
import '../tokens.dart';

/// One tab in [LineTabs].
class LineTab<T> {
  const LineTab(this.value, this.label, {this.alert = false});

  final T value;
  final String label;

  /// Shows a small red dot next to the label.
  final bool alert;
}

/// Mono underline tabs that split a long screen into one section at a time.
class LineTabs<T> extends StatelessWidget {
  const LineTabs({super.key, required this.tabs, required this.selected, required this.onSelect});

  final List<LineTab<T>> tabs;
  final T selected;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Row(
      children: [
        for (final t in tabs)
          Expanded(
            child: InkWell(
              onTap: () => onSelect(t.value),
              child: Container(
                height: kTouch,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: t.value == selected ? p.accent : p.border,
                      width: t.value == selected ? 2 : 1,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        t.label.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SlashTheme.label(p, size: 10.5, color: t.value == selected ? p.text : p.textFaint),
                      ),
                    ),
                    if (t.alert) ...[
                      const SizedBox(width: 4),
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(color: p.danger, shape: BoxShape.circle),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// The line under a tab: a short summary and the tab's actions, without
/// repeating the tab's name as a heading.
class TabBarRow extends StatelessWidget {
  const TabBarRow({super.key, this.summary, this.leading, this.actions = const []});

  final String? summary;

  /// Shown before the summary (a status dot, say).
  final Widget? leading;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, Space.sm, 2, Space.sm),
      child: SizedBox(
        height: 34,
        child: Row(
          children: [
            ?leading,
            Expanded(
              child: Text(
                summary ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: SlashTheme.mono(size: 11.5, color: p.textFaint),
              ),
            ),
            ...actions,
          ],
        ),
      ),
    );
  }
}
