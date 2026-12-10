import 'package:flutter/material.dart';

/// Slash design tokens. Dark-first, zinc neutrals with an electric violet
/// accent; status colours tuned to stay legible on both themes.
@immutable
class SlashPalette extends ThemeExtension<SlashPalette> {
  const SlashPalette({
    required this.canvas,
    required this.surface,
    required this.raised,
    required this.overlay,
    required this.border,
    required this.borderStrong,
    required this.text,
    required this.textMuted,
    required this.textFaint,
    required this.accent,
    required this.accentSoft,
    required this.onAccent,
    required this.success,
    required this.warning,
    required this.danger,
    required this.info,
    required this.diffAdd,
    required this.diffDelete,
  });

  final Color canvas;
  final Color surface;
  final Color raised;
  final Color overlay;
  final Color border;
  final Color borderStrong;
  final Color text;
  final Color textMuted;
  final Color textFaint;
  final Color accent;
  final Color accentSoft;
  final Color onAccent;
  final Color success;
  final Color warning;
  final Color danger;
  final Color info;
  final Color diffAdd;
  final Color diffDelete;

  static const dark = SlashPalette(
    canvas: Color(0xFF09090B),
    surface: Color(0xFF111113),
    raised: Color(0xFF18181B),
    overlay: Color(0xFF1F1F23),
    border: Color(0xFF26262B),
    borderStrong: Color(0xFF3A3A42),
    text: Color(0xFFF4F4F5),
    textMuted: Color(0xFFA1A1AA),
    textFaint: Color(0xFF6B6B76),
    accent: Color(0xFF8B5CF6),
    accentSoft: Color(0x298B5CF6),
    onAccent: Color(0xFFFFFFFF),
    success: Color(0xFF34D399),
    warning: Color(0xFFFBBF24),
    danger: Color(0xFFF87171),
    info: Color(0xFF60A5FA),
    diffAdd: Color(0x2234D399),
    diffDelete: Color(0x22F87171),
  );

  static const light = SlashPalette(
    canvas: Color(0xFFFAFAFA),
    surface: Color(0xFFFFFFFF),
    raised: Color(0xFFF4F4F5),
    overlay: Color(0xFFFFFFFF),
    border: Color(0xFFE4E4E7),
    borderStrong: Color(0xFFD4D4D8),
    text: Color(0xFF09090B),
    textMuted: Color(0xFF52525B),
    textFaint: Color(0xFF8E8E98),
    accent: Color(0xFF7C3AED),
    accentSoft: Color(0x1F7C3AED),
    onAccent: Color(0xFFFFFFFF),
    success: Color(0xFF059669),
    warning: Color(0xFFD97706),
    danger: Color(0xFFDC2626),
    info: Color(0xFF2563EB),
    diffAdd: Color(0x2210B981),
    diffDelete: Color(0x22EF4444),
  );

  @override
  SlashPalette copyWith() => this;

  @override
  SlashPalette lerp(SlashPalette? other, double t) {
    if (other == null) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return SlashPalette(
      canvas: l(canvas, other.canvas),
      surface: l(surface, other.surface),
      raised: l(raised, other.raised),
      overlay: l(overlay, other.overlay),
      border: l(border, other.border),
      borderStrong: l(borderStrong, other.borderStrong),
      text: l(text, other.text),
      textMuted: l(textMuted, other.textMuted),
      textFaint: l(textFaint, other.textFaint),
      accent: l(accent, other.accent),
      accentSoft: l(accentSoft, other.accentSoft),
      onAccent: l(onAccent, other.onAccent),
      success: l(success, other.success),
      warning: l(warning, other.warning),
      danger: l(danger, other.danger),
      info: l(info, other.info),
      diffAdd: l(diffAdd, other.diffAdd),
      diffDelete: l(diffDelete, other.diffDelete),
    );
  }
}

abstract final class Space {
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 24.0;
  static const xxl = 32.0;
}

abstract final class Radii {
  static const sm = Radius.circular(6);
  static const md = Radius.circular(10);
  static const lg = Radius.circular(14);
  static const xl = Radius.circular(20);
}

abstract final class Motion {
  static const fast = Duration(milliseconds: 140);
  static const medium = Duration(milliseconds: 240);
  static const curve = Curves.easeOutCubic;
}

/// Breakpoints for the adaptive shell.
abstract final class Breakpoints {
  static const compact = 640.0;
  static const expanded = 1100.0;
}

extension SlashContext on BuildContext {
  SlashPalette get palette =>
      Theme.of(this).extension<SlashPalette>() ?? SlashPalette.dark;
  TextTheme get text => Theme.of(this).textTheme;
  bool get isCompact => MediaQuery.sizeOf(this).width < Breakpoints.compact;
  bool get isExpanded => MediaQuery.sizeOf(this).width >= Breakpoints.expanded;
}
