import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import '../tokens.dart';

/// Bordered surface — the basic building block of every screen.
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(Space.lg),
    this.onTap,
    this.color,
    this.borderColor,
    this.radius = Radii.lg,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final Color? color;
  final Color? borderColor;
  final Radius radius;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.all(radius),
      side: BorderSide(color: borderColor ?? p.border),
    );
    return Material(
      color: color ?? p.surface,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        hoverColor: p.raised,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

enum Tone { neutral, accent, success, warning, danger, info }

extension ToneColor on Tone {
  Color color(SlashPalette p) => switch (this) {
    Tone.neutral => p.textMuted,
    Tone.accent => p.accent,
    Tone.success => p.success,
    Tone.warning => p.warning,
    Tone.danger => p.danger,
    Tone.info => p.info,
  };
}

/// Mono tag: statuses, counts, branch names. Upper-cased, tracked, squared.
class Pill extends StatelessWidget {
  const Pill(this.label, {super.key, this.tone = Tone.neutral, this.icon, this.solid = false});

  final String label;
  final Tone tone;
  final IconData? icon;

  /// Filled with the tone colour (for the loudest states: FAILED, LIVE).
  final bool solid;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final c = tone == Tone.neutral ? p.textMuted : tone.color(p);
    final fg = solid ? p.onAccent : c;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: solid ? c : Colors.transparent,
        borderRadius: const BorderRadius.all(Radii.xs),
        border: Border.all(color: solid ? c : (tone == Tone.neutral ? p.borderStrong : c.withValues(alpha: 0.7))),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[Icon(icon, size: 11, color: fg), const SizedBox(width: 4)],
          Text(label.toUpperCase(), style: SlashTheme.label(p, color: fg, size: 10).copyWith(fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

/// Live status indicator with an optional soft pulse.
class StatusDot extends StatefulWidget {
  const StatusDot({super.key, this.tone = Tone.success, this.pulse = false});

  final Tone tone;
  final bool pulse;

  @override
  State<StatusDot> createState() => _StatusDotState();
}

class _StatusDotState extends State<StatusDot>
    with SingleTickerProviderStateMixin {
  late final _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  @override
  void initState() {
    super.initState();
    if (widget.pulse) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(StatusDot old) {
    super.didUpdateWidget(old);
    if (widget.pulse && !_ctrl.isAnimating) _ctrl.repeat();
    if (!widget.pulse) _ctrl.stop();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.tone.color(context.palette);
    return SizedBox.square(
      dimension: 14,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) => Stack(
          alignment: Alignment.center,
          children: [
            if (widget.pulse)
              Container(
                width: 6 + 8 * _ctrl.value,
                height: 6 + 8 * _ctrl.value,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: c.withValues(alpha: 0.35 * (1 - _ctrl.value)),
                ),
              ),
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(shape: BoxShape.circle, color: c),
            ),
          ],
        ),
      ),
    );
  }
}

/// The system's section marker: `/ title` in tracked mono.
class SectionHeader extends StatelessWidget {
  const SectionHeader(this.title, {super.key, this.trailing, this.padding, this.accent = false});

  final String title;
  final Widget? trailing;
  final EdgeInsetsGeometry? padding;

  /// Draw the slash in the accent colour (page-level eyebrows).
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(2, Space.lg, 2, Space.sm),
      child: Row(
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: '/ ', style: TextStyle(color: p.accent)),
                TextSpan(text: title.toUpperCase(), style: TextStyle(color: accent ? p.accent : p.textFaint)),
              ]),
              style: SlashTheme.label(p),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// Mono "see all →" link used in section headers.
class SectionLink extends StatelessWidget {
  const SectionLink(this.label, {super.key, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return InkWell(
      onTap: onTap,
      borderRadius: const BorderRadius.all(Radii.sm),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: Text('$label →', style: SlashTheme.mono(size: 11.5, color: p.accent, height: 1.2)),
      ),
    );
  }
}

/// The brand mark: a slash on a signal-orange tile.
class SlashMark extends StatelessWidget {
  const SlashMark({super.key, this.size = 28});

  final double size;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.all(Radius.circular(size * 0.22))),
      child: Text(
        '/',
        style: TextStyle(color: p.onAccent, fontWeight: FontWeight.w800, fontSize: size * 0.64, height: 1),
      ),
    );
  }
}

/// Friendly empty / zero state.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Space.xxl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: const BorderRadius.all(Radii.lg),
                  border: Border.all(color: p.borderStrong),
                ),
                child: Icon(icon, color: p.accent, size: 22),
              ),
              const SizedBox(height: Space.lg),
              Text(
                title,
                textAlign: TextAlign.center,
                style: context.text.titleMedium,
              ),
              if (message != null) ...[
                const SizedBox(height: Space.sm),
                Text(
                  message!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: p.textMuted, height: 1.45),
                ),
              ],
              if (action != null) ...[
                const SizedBox(height: Space.lg),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Keyboard key hint, e.g. ⌘K.
class Kbd extends StatelessWidget {
  const Kbd(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: p.raised,
        borderRadius: const BorderRadius.all(Radii.xs),
        border: Border.all(color: p.borderStrong),
      ),
      child: Text(
        label,
        style: SlashTheme.mono(size: 10.5, color: p.textMuted, height: 1.2),
      ),
    );
  }
}

/// Circular avatar from a URL with an initial fallback.
class Avatar extends StatelessWidget {
  const Avatar({super.key, this.url, required this.name, this.size = 28});

  final String? url;
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final initial = name.isEmpty ? '?' : name[0].toUpperCase();
    final fallback = Center(
      child: Text(
        initial,
        style: TextStyle(
          fontSize: size * 0.42,
          fontWeight: FontWeight.w600,
          color: p.textMuted,
        ),
      ),
    );
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: p.overlay,
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: url == null || url!.isEmpty
          ? fallback
          : Image.network(
              url!,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => fallback,
            ),
    );
  }
}

/// Page header used at the top of every module.
class PageHeader extends StatelessWidget {
  const PageHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.actions = const [],
    this.leading,
  });

  final String title;
  final String? subtitle;
  final List<Widget> actions;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.xl, Space.xl, Space.lg, Space.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: Space.md)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: context.text.headlineSmall),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: context.palette.textMuted),
                  ),
                ],
              ],
            ),
          ),
          ...actions,
        ],
      ),
    );
  }
}

/// Toasts that match the theme.
void showToast(
  BuildContext context,
  String message, {
  Tone tone = Tone.neutral,
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final p = context.palette;
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Icon(
              switch (tone) {
                Tone.success => Icons.check_circle_rounded,
                Tone.danger => Icons.error_rounded,
                Tone.warning => Icons.warning_rounded,
                _ => Icons.info_rounded,
              },
              size: 18,
              color: tone.color(p),
            ),
            const SizedBox(width: Space.sm),
            Expanded(child: Text(message)),
          ],
        ),
        action: actionLabel == null
            ? null
            : SnackBarAction(
                label: actionLabel,
                onPressed: onAction ?? () {},
                textColor: p.accent,
              ),
      ),
    );
}

Future<void> copyToClipboard(BuildContext context, String text,
    {String label = 'Copied'}) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) showToast(context, label, tone: Tone.success);
}

/// Confirmation dialog for destructive or outward-facing actions.
Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String message,
  String confirmLabel = 'Confirm',
  bool destructive = false,
}) async {
  final p = context.palette;
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(message, style: TextStyle(color: p.textMuted, height: 1.45)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text('Cancel', style: TextStyle(color: p.textMuted)),
        ),
        FilledButton(
          style: destructive
              ? FilledButton.styleFrom(backgroundColor: p.danger)
              : null,
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return ok ?? false;
}

/// Rows inside one bordered container, separated by hairlines.
class RuledList extends StatelessWidget {
  const RuledList({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: p.border),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.all(Radii.lg),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, c) in children.indexed) ...[if (i > 0) Divider(height: 1, color: p.border), c],
            ],
          ),
        ),
      ),
    );
  }
}
