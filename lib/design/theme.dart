import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import 'tokens.dart';

abstract final class SlashTheme {
  /// Interface face: Geist. Data, labels and code: Geist Mono.
  static String get fontFamily => GoogleFonts.geist().fontFamily!;
  static String get monoFamily => GoogleFonts.geistMono().fontFamily!;

  /// Monospace style for code, logs, paths and figures.
  static TextStyle mono({double size = 13, Color? color, FontWeight? weight, double height = 1.5}) =>
      GoogleFonts.geistMono(fontSize: size, color: color, fontWeight: weight, height: height);

  /// The system's signature micro-label: mono, uppercase, tracked.
  static TextStyle label(SlashPalette p, {Color? color, double size = 11}) => GoogleFonts.geistMono(
    fontSize: size,
    letterSpacing: size * 0.12,
    fontWeight: FontWeight.w500,
    color: color ?? p.textFaint,
    height: 1.2,
  );

  static ThemeData dark() => _build(SlashPalette.dark, Brightness.dark);
  static ThemeData light() => _build(SlashPalette.light, Brightness.light);

  static ThemeData _build(SlashPalette p, Brightness brightness) {
    final family = fontFamily;
    final scheme = ColorScheme(
      brightness: brightness,
      primary: p.accent,
      onPrimary: p.onAccent,
      secondary: p.accent,
      onSecondary: p.onAccent,
      error: p.danger,
      onError: p.onAccent,
      surface: p.canvas,
      onSurface: p.text,
      onSurfaceVariant: p.textMuted,
      surfaceContainerLowest: p.canvas,
      surfaceContainerLow: p.surface,
      surfaceContainer: p.surface,
      surfaceContainerHigh: p.raised,
      surfaceContainerHighest: p.overlay,
      outline: p.borderStrong,
      outlineVariant: p.border,
    );

    final base = brightness == Brightness.dark ? Typography.material2021().white : Typography.material2021().black;
    TextStyle? t(TextStyle? s, {FontWeight? w, double? ls, double? size, double? h}) => s?.copyWith(
      fontFamily: family,
      fontWeight: w,
      letterSpacing: ls,
      fontSize: size,
      height: h,
      color: p.text,
    );
    final text = base
        .apply(fontFamily: family, bodyColor: p.text, displayColor: p.text)
        .copyWith(
          displayLarge: t(base.displayLarge, w: FontWeight.w600, ls: -2),
          displayMedium: t(base.displayMedium, w: FontWeight.w600, ls: -1.6),
          displaySmall: t(base.displaySmall, w: FontWeight.w600, ls: -1.2, size: 34, h: 1.08),
          headlineMedium: t(base.headlineMedium, w: FontWeight.w600, ls: -0.9, size: 28, h: 1.1),
          headlineSmall: t(base.headlineSmall, w: FontWeight.w600, ls: -0.6, size: 23, h: 1.15),
          titleLarge: t(base.titleLarge, w: FontWeight.w600, ls: -0.3, size: 19),
          titleMedium: t(base.titleMedium, w: FontWeight.w600, ls: -0.1, size: 15.5),
          titleSmall: t(base.titleSmall, w: FontWeight.w600, size: 14),
          bodyLarge: t(base.bodyLarge, size: 15.5, h: 1.5),
          bodyMedium: t(base.bodyMedium, size: 14, h: 1.45),
          bodySmall: base.bodySmall?.copyWith(fontFamily: family, fontSize: 12.5, color: p.textMuted),
          labelLarge: t(base.labelLarge, w: FontWeight.w600, size: 14),
          labelSmall: label(p),
        );

    final border = OutlineInputBorder(
      borderRadius: const BorderRadius.all(Radii.md),
      borderSide: BorderSide(color: p.border),
    );
    const shape = RoundedRectangleBorder(borderRadius: BorderRadius.all(Radii.md));
    final buttonText = TextStyle(fontFamily: family, fontWeight: FontWeight.w600, fontSize: 14.5);

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: family,
      textTheme: text,
      scaffoldBackgroundColor: p.canvas,
      canvasColor: p.canvas,
      dividerColor: p.border,
      splashFactory: InkRipple.splashFactory,
      highlightColor: p.raised,
      hoverColor: p.raised,
      extensions: [p],
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      appBarTheme: AppBarTheme(
        backgroundColor: p.canvas,
        foregroundColor: p.text,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.titleMedium,
        shape: Border(bottom: BorderSide(color: p.border)),
      ),
      dividerTheme: DividerThemeData(color: p.border, thickness: 1, space: 1),
      cardTheme: CardThemeData(
        color: p.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radii.lg),
          side: BorderSide(color: p.border),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.surface,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        hintStyle: TextStyle(color: p.textFaint),
        labelStyle: TextStyle(color: p.textMuted),
        floatingLabelStyle: TextStyle(color: p.accent),
        helperStyle: TextStyle(color: p.textFaint, fontSize: 12),
        prefixIconColor: p.textFaint,
        suffixIconColor: p.textMuted,
        border: border,
        enabledBorder: border,
        focusedBorder: border.copyWith(borderSide: BorderSide(color: p.accent, width: 1.2)),
        errorBorder: border.copyWith(borderSide: BorderSide(color: p.danger)),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: p.accent,
          foregroundColor: p.onAccent,
          disabledBackgroundColor: p.raised,
          disabledForegroundColor: p.textFaint,
          minimumSize: const Size(0, kTouch),
          padding: const EdgeInsets.symmetric(horizontal: 18),
          shape: shape,
          textStyle: buttonText,
          elevation: 0,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: p.text,
          minimumSize: const Size(0, kTouch),
          side: BorderSide(color: p.borderStrong),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          shape: shape,
          textStyle: buttonText,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: p.accent,
          minimumSize: const Size(0, 40),
          shape: shape,
          textStyle: buttonText.copyWith(fontSize: 13.5),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: p.textMuted,
          minimumSize: const Size(kTouch, kTouch),
          shape: shape,
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.raised : p.surface),
          foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.text : p.textFaint),
          side: WidgetStatePropertyAll(BorderSide(color: p.border)),
          shape: const WidgetStatePropertyAll(shape),
          minimumSize: const WidgetStatePropertyAll(Size(0, kTouch)),
          textStyle: WidgetStatePropertyAll(TextStyle(fontFamily: family, fontWeight: FontWeight.w500, fontSize: 13.5)),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: p.surface,
        selectedColor: p.accentSoft,
        side: BorderSide(color: p.border),
        labelStyle: TextStyle(color: p.text, fontSize: 13, fontFamily: family),
        secondaryLabelStyle: TextStyle(color: p.accent, fontSize: 13, fontFamily: family),
        checkmarkColor: p.accent,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        shape: const StadiumBorder(),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: p.textMuted,
        textColor: p.text,
        minTileHeight: 52,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radii.md)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        modalBarrierColor: Colors.black.withValues(alpha: 0.6),
        showDragHandle: true,
        dragHandleColor: p.borderStrong,
        dragHandleSize: const Size(36, 4),
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radii.xl),
          side: BorderSide(color: p.borderStrong),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: text.titleLarge,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radii.xl),
          side: BorderSide(color: p.border),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.raised,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radii.md),
          side: BorderSide(color: p.border),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: p.raised,
        contentTextStyle: TextStyle(color: p.text, fontFamily: family),
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radii.md),
          side: BorderSide(color: p.borderStrong),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: p.raised,
          borderRadius: const BorderRadius.all(Radii.sm),
          border: Border.all(color: p.border),
        ),
        textStyle: TextStyle(color: p.text, fontSize: 12, fontFamily: family),
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: p.text,
        unselectedLabelColor: p.textFaint,
        labelStyle: label(p, color: p.text, size: 10.5),
        unselectedLabelStyle: label(p, size: 10.5),
        indicatorColor: p.accent,
        indicator: UnderlineTabIndicator(borderSide: BorderSide(color: p.accent, width: 2)),
        dividerColor: p.border,
        indicatorSize: TabBarIndicatorSize.tab,
        tabAlignment: TabAlignment.start,
        overlayColor: WidgetStatePropertyAll(p.raised),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: p.canvas,
        indicatorColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        height: 64,
        labelTextStyle: WidgetStateProperty.resolveWith(
          (s) => label(p, size: 10, color: s.contains(WidgetState.selected) ? p.text : p.textFaint),
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: p.accent, linearTrackColor: p.raised),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStatePropertyAll(p.borderStrong),
        radius: Radii.sm,
        thickness: const WidgetStatePropertyAll(4),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.onAccent : p.textFaint),
        trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.accent : p.raised),
        trackOutlineColor: WidgetStatePropertyAll(p.border),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.accent : Colors.transparent),
        checkColor: WidgetStatePropertyAll(p.onAccent),
        side: BorderSide(color: p.borderStrong, width: 1.2),
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radii.xs)),
      ),
    );
  }
}
