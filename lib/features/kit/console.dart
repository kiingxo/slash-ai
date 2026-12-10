import 'package:flutter/material.dart';

import '../../design/design.dart';
import '../../kit/kit_state.dart';
import '../../kit/net.dart';

Color kitToneColor(SlashPalette p, KitTone t) => switch (t) {
  KitTone.plain => p.text,
  KitTone.dim => p.textFaint,
  KitTone.good => p.success,
  KitTone.warn => p.warning,
  KitTone.bad => p.danger,
  KitTone.accent => p.accent,
};

/// One run, rendered like a terminal: the prompt, a verdict, then keyed lines.
class KitConsoleBlock extends StatelessWidget {
  const KitConsoleBlock({super.key, required this.entry, this.actions = const []});

  final KitEntry entry;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final r = entry.result;
    final t = entry.at.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return Container(
      margin: const EdgeInsets.only(bottom: Space.md),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: entry.error != null ? p.danger.withValues(alpha: 0.6) : p.border),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 6, 8),
            child: Row(
              children: [
                Text('\$ ', style: SlashTheme.mono(size: 12.5, color: p.accent)),
                Expanded(
                  child: Text(
                    entry.prompt,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: SlashTheme.mono(size: 12.5, color: p.text),
                  ),
                ),
                Text(
                  entry.running
                      ? ''
                      : '${two(t.hour)}:${two(t.minute)}:${two(t.second)} · ${entry.took?.inMilliseconds ?? 0}ms',
                  style: SlashTheme.mono(size: 10.5, color: p.textFaint),
                ),
                ...actions,
              ],
            ),
          ),
          Divider(height: 1, color: p.border),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
            child: entry.running
                ? Row(
                    children: [
                      const SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.5)),
                      const SizedBox(width: 10),
                      Text(
                        'running ${entry.tool.title.toLowerCase()} from ${entry.where}…',
                        style: SlashTheme.mono(size: 12, color: p.textMuted),
                      ),
                    ],
                  )
                : entry.error != null
                ? SelectableText(entry.error!, style: SlashTheme.mono(size: 12, color: p.danger, height: 1.45))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (r!.summary != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(r.summary!, style: const TextStyle(fontWeight: FontWeight.w600, height: 1.35)),
                        ),
                      for (final l in r.lines)
                        if (l.text.isEmpty && l.key == null)
                          const SizedBox(height: 6)
                        else
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (l.key != null)
                                  SizedBox(
                                    width: 92,
                                    child: Text(
                                      l.key!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: SlashTheme.mono(size: 11.5, color: p.textFaint),
                                    ),
                                  ),
                                Expanded(
                                  child: SelectableText(
                                    l.text,
                                    style: SlashTheme.mono(size: 11.5, color: kitToneColor(p, l.tone), height: 1.45),
                                  ),
                                ),
                              ],
                            ),
                          ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
