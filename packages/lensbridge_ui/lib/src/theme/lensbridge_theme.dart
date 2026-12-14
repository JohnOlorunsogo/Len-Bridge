import 'package:flutter/material.dart';

/// 8-point grid spacing tokens shared across macOS and Android Continuity UIs.
abstract final class LensBridgeSpacing {
  /// Extra-tight 4 dp gap.
  static const double xs = 4;

  /// Tight 8 dp gap.
  static const double sm = 8;

  /// Compact 12 dp gap.
  static const double md = 12;

  /// Standard 16 dp gap.
  static const double lg = 16;

  /// Card & section 24 dp padding.
  static const double xl = 24;

  /// Major layout 32 dp rhythm.
  static const double xxl = 32;
}

/// Minimalist Material 3 light & dark themes tuned for WCAG AA/AAA contrast.
abstract final class LensBridgeTheme {
  /// High-contrast Studio Light theme (60% neutral surface, 30% ink, 10% accent).
  static ThemeData light() {
    const scheme = ColorScheme(
      brightness: Brightness.light,
      primary: Color(0xFF1D4ED8),
      onPrimary: Color(0xFFFFFFFF),
      primaryContainer: Color(0xFFDBEAFE),
      onPrimaryContainer: Color(0xFF0F172A),
      secondary: Color(0xFF047857),
      onSecondary: Color(0xFFFFFFFF),
      secondaryContainer: Color(0xFFD1FAE5),
      onSecondaryContainer: Color(0xFF064E3B),
      tertiary: Color(0xFF4338CA),
      onTertiary: Color(0xFFFFFFFF),
      error: Color(0xFFB91C1C),
      onError: Color(0xFFFFFFFF),
      surface: Color(0xFFF8FAFC),
      onSurface: Color(0xFF0F172A),
      onSurfaceVariant: Color(0xFF334155),
      outline: Color(0xFF64748B),
      outlineVariant: Color(0xFFCBD5E1),
      shadow: Color(0x140F172A),
      scrim: Color(0x660F172A),
      inverseSurface: Color(0xFF0F172A),
      onInverseSurface: Color(0xFFF8FAFC),
      inversePrimary: Color(0xFF93C5FD),
    );
    return _buildTheme(scheme);
  }

  /// High-contrast Studio Dark theme designed for low-glare video editing & menu bar use.
  static ThemeData dark() {
    const scheme = ColorScheme(
      brightness: Brightness.dark,
      primary: Color(0xFF93C5FD),
      onPrimary: Color(0xFF0B192C),
      primaryContainer: Color(0xFF1E3A8A),
      onPrimaryContainer: Color(0xFFEFF6FF),
      secondary: Color(0xFF6EE7B7),
      onSecondary: Color(0xFF052E16),
      secondaryContainer: Color(0xFF064E3B),
      onSecondaryContainer: Color(0xFFECFDF5),
      tertiary: Color(0xFFA5B4FC),
      onTertiary: Color(0xFF1E1B4B),
      error: Color(0xFFFCA5A5),
      onError: Color(0xFF450A0A),
      surface: Color(0xFF0B0F17),
      onSurface: Color(0xFFF1F5F9),
      onSurfaceVariant: Color(0xFFCBD5E1),
      outline: Color(0xFF94A3B8),
      outlineVariant: Color(0xFF1E293B),
      shadow: Color(0x66000000),
      scrim: Color(0x99000000),
      inverseSurface: Color(0xFFF1F5F9),
      onInverseSurface: Color(0xFF0F172A),
      inversePrimary: Color(0xFF1D4ED8),
    );
    return _buildTheme(scheme);
  }

  /// Tabular-figure text style for jitter-free FPS, bitrate, and latency numbers.
  static TextStyle tabularMetricStyle(TextStyle? base) =>
      (base ?? const TextStyle()).copyWith(
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      );

  static ThemeData _buildTheme(ColorScheme scheme) => ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: 1,
      space: 1,
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: scheme.brightness == Brightness.dark
          ? const Color(0xFF111827)
          : const Color(0xFFFFFFFF),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
    visualDensity: VisualDensity.standard,
  );
}
