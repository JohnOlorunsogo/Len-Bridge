import 'package:flutter/material.dart';

/// 4-point spacing scale shared by the Mac and Android apps.
abstract final class LensBridgeSpacing {
  /// 4 dp.
  static const double xs = 4;

  /// 8 dp.
  static const double sm = 8;

  /// 12 dp.
  static const double md = 12;

  /// 16 dp.
  static const double lg = 16;

  /// 24 dp.
  static const double xl = 24;

  /// 32 dp.
  static const double xxl = 32;
}

/// Corner radii, largest for the viewfinder and smallest for dense controls.
abstract final class LensBridgeRadii {
  /// The viewfinder: the one rounded-off "glass" element on screen.
  static const double viewfinder = 18;

  /// Panels that group controls.
  static const double panel = 14;

  /// Buttons and inputs.
  static const double control = 10;

  /// Segments inside a segmented control.
  static const double segment = 7;
}

/// Raw brand colours. Widgets read colours from the theme, not from here.
abstract final class LensBridgePalette {
  /// Camera-body graphite (dark background).
  static const Color graphite = Color(0xFF1A1D20);

  /// Raised graphite (dark panels).
  static const Color graphiteRaised = Color(0xFF24282C);

  /// Graphite hairlines.
  static const Color graphiteLine = Color(0xFF363B41);

  /// Bead-blasted aluminium (light background).
  static const Color alloy = Color(0xFFE3E4E0);

  /// Raised aluminium (light panels).
  static const Color alloyRaised = Color(0xFFF4F5F2);

  /// Aluminium hairlines.
  static const Color alloyLine = Color(0xFFC8CAC4);

  /// Engraving ink for text on aluminium.
  static const Color ink = Color(0xFF1B1E21);

  /// Engraving white for text on graphite.
  static const Color paint = Color(0xFFECEDE9);

  /// Cine-lens focus-mark yellow: the selection and focus accent.
  static const Color focusYellow = Color(0xFFF0C02E);

  /// Tally light: means "this camera is live", nothing else.
  static const Color tally = Color(0xFFE5432F);

  /// Index-mark green: connected and healthy.
  static const Color indexGreen = Color(0xFF3D9E6A);

  /// Viewfinder glass behind the picture.
  static const Color glass = Color(0xFF101214);
}

/// Brand colours that Material's [ColorScheme] has no slot for.
@immutable
class LensBridgeTokens extends ThemeExtension<LensBridgeTokens> {
  /// Creates [LensBridgeTokens].
  const LensBridgeTokens({
    required this.tally,
    required this.healthy,
    required this.focusMark,
    required this.onFocusMark,
    required this.glass,
    required this.osdText,
    required this.osdMuted,
    required this.frameLine,
  });

  /// Live/recording indicator.
  final Color tally;

  /// Connected/healthy indicator.
  final Color healthy;

  /// Selection accent (selected lens, active toggle).
  final Color focusMark;

  /// Text and icons on [focusMark].
  final Color onFocusMark;

  /// Viewfinder background.
  final Color glass;

  /// On-screen-display text over the viewfinder.
  final Color osdText;

  /// Secondary on-screen-display text.
  final Color osdMuted;

  /// Viewfinder frame-line corners.
  final Color frameLine;

  /// Reads the tokens from [context]'s theme.
  static LensBridgeTokens of(BuildContext context) =>
      Theme.of(context).extension<LensBridgeTokens>() ?? _dark;

  static const LensBridgeTokens _light = LensBridgeTokens(
    tally: Color(0xFFD23A27),
    healthy: Color(0xFF2E7D52),
    focusMark: LensBridgePalette.focusYellow,
    onFocusMark: LensBridgePalette.ink,
    glass: LensBridgePalette.glass,
    osdText: Color(0xFFF3F4F1),
    osdMuted: Color(0xFFB9BEC3),
    frameLine: Color(0xE6F3F4F1),
  );

  static const LensBridgeTokens _dark = LensBridgeTokens(
    tally: Color(0xFFFF5A45),
    healthy: Color(0xFF5CC48A),
    focusMark: LensBridgePalette.focusYellow,
    onFocusMark: LensBridgePalette.ink,
    glass: LensBridgePalette.glass,
    osdText: Color(0xFFF3F4F1),
    osdMuted: Color(0xFFB9BEC3),
    frameLine: Color(0xE6F3F4F1),
  );

  @override
  LensBridgeTokens copyWith({
    Color? tally,
    Color? healthy,
    Color? focusMark,
    Color? onFocusMark,
    Color? glass,
    Color? osdText,
    Color? osdMuted,
    Color? frameLine,
  }) => LensBridgeTokens(
    tally: tally ?? this.tally,
    healthy: healthy ?? this.healthy,
    focusMark: focusMark ?? this.focusMark,
    onFocusMark: onFocusMark ?? this.onFocusMark,
    glass: glass ?? this.glass,
    osdText: osdText ?? this.osdText,
    osdMuted: osdMuted ?? this.osdMuted,
    frameLine: frameLine ?? this.frameLine,
  );

  @override
  LensBridgeTokens lerp(LensBridgeTokens? other, double t) {
    if (other == null) {
      return this;
    }
    return LensBridgeTokens(
      tally: Color.lerp(tally, other.tally, t)!,
      healthy: Color.lerp(healthy, other.healthy, t)!,
      focusMark: Color.lerp(focusMark, other.focusMark, t)!,
      onFocusMark: Color.lerp(onFocusMark, other.onFocusMark, t)!,
      glass: Color.lerp(glass, other.glass, t)!,
      osdText: Color.lerp(osdText, other.osdText, t)!,
      osdMuted: Color.lerp(osdMuted, other.osdMuted, t)!,
      frameLine: Color.lerp(frameLine, other.frameLine, t)!,
    );
  }
}

/// Light and dark themes for both apps.
///
/// Type is Archivo for text and Archivo Expanded for headings, the wide
/// lettering engraved on lens barrels. Numbers use tabular figures.
abstract final class LensBridgeTheme {
  /// Font family for body text and controls.
  static const String textFamily = 'packages/lensbridge_ui/Archivo';

  /// Font family for headings and the wordmark.
  static const String displayFamily = 'packages/lensbridge_ui/ArchivoExpanded';

  /// Aluminium light theme.
  static ThemeData light() {
    const scheme = ColorScheme(
      brightness: Brightness.light,
      primary: LensBridgePalette.ink,
      onPrimary: LensBridgePalette.alloyRaised,
      primaryContainer: Color(0xFFD4D6D0),
      onPrimaryContainer: LensBridgePalette.ink,
      secondary: Color(0xFF7A5C00),
      onSecondary: Color(0xFFFFFFFF),
      secondaryContainer: LensBridgePalette.focusYellow,
      onSecondaryContainer: LensBridgePalette.ink,
      tertiary: Color(0xFF2E7D52),
      onTertiary: Color(0xFFFFFFFF),
      error: Color(0xFFB3261E),
      onError: Color(0xFFFFFFFF),
      errorContainer: Color(0xFFF6D8D3),
      onErrorContainer: Color(0xFF5C1410),
      surface: LensBridgePalette.alloy,
      onSurface: LensBridgePalette.ink,
      onSurfaceVariant: Color(0xFF474C52),
      surfaceContainerLowest: Color(0xFFFFFFFF),
      surfaceContainerLow: Color(0xFFEBECE8),
      surfaceContainer: LensBridgePalette.alloyRaised,
      surfaceContainerHigh: Color(0xFFFAFAF8),
      surfaceContainerHighest: Color(0xFFD9DBD5),
      outline: Color(0xFF7D838A),
      outlineVariant: LensBridgePalette.alloyLine,
      shadow: Color(0x1A1B1E21),
      scrim: Color(0x661B1E21),
      inverseSurface: LensBridgePalette.graphite,
      onInverseSurface: LensBridgePalette.paint,
      inversePrimary: LensBridgePalette.focusYellow,
    );
    return _build(scheme, LensBridgeTokens._light);
  }

  /// Graphite dark theme.
  static ThemeData dark() {
    const scheme = ColorScheme(
      brightness: Brightness.dark,
      primary: LensBridgePalette.focusYellow,
      onPrimary: LensBridgePalette.ink,
      primaryContainer: Color(0xFF4A3C0C),
      onPrimaryContainer: Color(0xFFF7DF8F),
      secondary: LensBridgePalette.focusYellow,
      onSecondary: LensBridgePalette.ink,
      secondaryContainer: LensBridgePalette.focusYellow,
      onSecondaryContainer: LensBridgePalette.ink,
      tertiary: Color(0xFF5CC48A),
      onTertiary: Color(0xFF07301A),
      error: Color(0xFFFF8A7A),
      onError: Color(0xFF4A0E07),
      errorContainer: Color(0xFF5C1D15),
      onErrorContainer: Color(0xFFFFDAD4),
      surface: LensBridgePalette.graphite,
      onSurface: LensBridgePalette.paint,
      onSurfaceVariant: Color(0xFFA9AFB5),
      surfaceContainerLowest: Color(0xFF141619),
      surfaceContainerLow: Color(0xFF1F2226),
      surfaceContainer: LensBridgePalette.graphiteRaised,
      surfaceContainerHigh: Color(0xFF2C3136),
      surfaceContainerHighest: Color(0xFF353A40),
      outline: Color(0xFF6C737A),
      outlineVariant: LensBridgePalette.graphiteLine,
      shadow: Color(0x66000000),
      scrim: Color(0x99000000),
      inverseSurface: LensBridgePalette.paint,
      onInverseSurface: LensBridgePalette.ink,
      inversePrimary: Color(0xFF7A5C00),
    );
    return _build(scheme, LensBridgeTokens._dark);
  }

  /// Tabular-figure style so changing numbers do not jitter.
  static TextStyle tabularMetricStyle(TextStyle? base) =>
      (base ?? const TextStyle()).copyWith(
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      );

  static TextTheme _textTheme(Color ink, Color muted) {
    TextStyle display(double size, FontWeight weight, double height) =>
        TextStyle(
          fontFamily: displayFamily,
          fontSize: size,
          fontWeight: weight,
          height: height,
          color: ink,
        );
    TextStyle text(
      double size,
      FontWeight weight,
      double height, {
      Color? color,
    }) => TextStyle(
      fontFamily: textFamily,
      fontSize: size,
      fontWeight: weight,
      height: height,
      color: color ?? ink,
    );

    return TextTheme(
      displaySmall: display(34, FontWeight.w600, 1.12),
      headlineMedium: display(28, FontWeight.w600, 1.15),
      headlineSmall: display(22, FontWeight.w600, 1.2),
      titleLarge: display(18, FontWeight.w600, 1.25),
      titleMedium: text(16, FontWeight.w600, 1.3),
      titleSmall: text(14, FontWeight.w600, 1.3),
      bodyLarge: text(16, FontWeight.w400, 1.45),
      bodyMedium: text(14, FontWeight.w400, 1.45),
      bodySmall: text(12.5, FontWeight.w400, 1.4, color: muted),
      labelLarge: text(14, FontWeight.w600, 1.2),
      labelMedium: text(12.5, FontWeight.w500, 1.2),
      labelSmall: text(11.5, FontWeight.w500, 1.2, color: muted),
    );
  }

  static ThemeData _build(ColorScheme scheme, LensBridgeTokens tokens) {
    final textTheme = _textTheme(scheme.onSurface, scheme.onSurfaceVariant);
    final controlShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(LensBridgeRadii.control),
    );
    const controlSize = Size(48, 48);
    const controlPadding = EdgeInsets.symmetric(
      horizontal: LensBridgeSpacing.lg,
      vertical: LensBridgeSpacing.sm,
    );

    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      fontFamily: textFamily,
      textTheme: textTheme,
      scaffoldBackgroundColor: scheme.surface,
      extensions: <ThemeExtension<dynamic>>[tokens],
      visualDensity: VisualDensity.standard,
      splashFactory: InkSparkle.splashFactory,
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant,
        thickness: 1,
        space: 1,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surfaceContainer,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.panel),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: controlSize,
          padding: controlPadding,
          shape: controlShape,
          textStyle: textTheme.labelLarge,
          backgroundColor: scheme.primary,
          foregroundColor: scheme.onPrimary,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: controlSize,
          padding: controlPadding,
          shape: controlShape,
          textStyle: textTheme.labelLarge,
          foregroundColor: scheme.onSurface,
          side: BorderSide(color: scheme.outline),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: controlSize,
          padding: controlPadding,
          shape: controlShape,
          textStyle: textTheme.labelLarge,
          foregroundColor: scheme.onSurface,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: controlSize,
          foregroundColor: scheme.onSurface,
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (Set<WidgetState> s) => s.contains(WidgetState.selected)
              ? tokens.onFocusMark
              : scheme.outline,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (Set<WidgetState> s) => s.contains(WidgetState.selected)
              ? tokens.focusMark
              : scheme.surfaceContainerHighest,
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (Set<WidgetState> s) => s.contains(WidgetState.selected)
              ? tokens.focusMark
              : scheme.outline,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerLow,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
          borderSide: BorderSide(color: scheme.outline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
          borderSide: BorderSide(color: scheme.outline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
          borderSide: BorderSide(color: scheme.onSurface, width: 2),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        textStyle: textTheme.labelMedium?.copyWith(
          color: scheme.onInverseSurface,
        ),
        decoration: BoxDecoration(
          color: scheme.inverseSurface,
          borderRadius: BorderRadius.circular(LensBridgeRadii.segment),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: scheme.onInverseSurface,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
        ),
      ),
    );
  }
}
