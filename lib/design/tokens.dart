import 'package:flutter/material.dart';

/// Slash design tokens. Dark-first "control room": warm graphite neutrals,
/// a single signal-orange accent, hairline rules and mono labels.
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

  /// "Control room": warm graphite, one signal-orange accent.
  static const dark = SlashPalette(
    canvas: Color(0xFF0B0B0A),
    surface: Color(0xFF121211),
    raised: Color(0xFF1A1A18),
    overlay: Color(0xFF1F1E1B),
    border: Color(0xFF2A2925),
    borderStrong: Color(0xFF3A3934),
    text: Color(0xFFEDEBE4),
    textMuted: Color(0xFFA3A098),
    textFaint: Color(0xFF8A877F),
    accent: Color(0xFFFF6B2C),
    accentSoft: Color(0xFF2A1A10),
    onAccent: Color(0xFF0B0B0A),
    success: Color(0xFF6FCF8A),
    warning: Color(0xFFF2C14E),
    danger: Color(0xFFF0506E),
    info: Color(0xFF6CB6FF),
    diffAdd: Color(0xFF12201A),
    diffDelete: Color(0xFF24131A),
  );

  /// Paper variant of the same system.
  static const light = SlashPalette(
    canvas: Color(0xFFF6F5F1),
    surface: Color(0xFFFFFFFF),
    raised: Color(0xFFF0EEE8),
    overlay: Color(0xFFE9E7E0),
    border: Color(0xFFDEDBD2),
    borderStrong: Color(0xFFC9C5BA),
    text: Color(0xFF141413),
    textMuted: Color(0xFF55534D),
    textFaint: Color(0xFF6E6B64),
    accent: Color(0xFFC4420C),
    accentSoft: Color(0xFFFBE6DA),
    onAccent: Color(0xFFFFFFFF),
    success: Color(0xFF1E7A3E),
    warning: Color(0xFF8A5A00),
    danger: Color(0xFFC0284A),
    info: Color(0xFF1F5FAD),
    diffAdd: Color(0xFFE3F3E7),
    diffDelete: Color(0xFFF8E1E6),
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
  static const xs = Radius.circular(3);
  static const sm = Radius.circular(6);
  static const md = Radius.circular(10);
  static const lg = Radius.circular(12);
  static const xl = Radius.circular(18);
}

/// Minimum touch target.
const kTouch = 44.0;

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
