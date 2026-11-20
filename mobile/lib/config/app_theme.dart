import 'package:flutter/material.dart';

/// Soft blue RoadAssist surfaces. Keep the established brand colors and
/// Material 3 controls while making content cards distinguishable from pages.
class AppTheme {
  AppTheme._();

  static const Color primaryColor = Color(0xFF0B5D6B);
  static const Color secondaryColor = Color(0xFFE67E22);
  static const Color pageColor = Color(0xFFE7F6FC);
  static const Color surfaceColor = Color(0xFFFFFFFF);
  static const Color headerColor = Color(0xFFF0FBFF);
  // Slightly stronger surface only for the authenticated role navigation
  // shells. The authentication and account editing headers stay unchanged.
  // A cohesive but visibly separate blue-teal top bar. Unlike pageGlow,
  // the header uses only muted teal tones (not mint/sky background colours).
  // Keep the existing brand text, role chips, elevation and navigation intact.
  static const Color authenticatedHeaderColor = Color(0xFFACD2DB);
  static const Color authenticatedHeaderShadow = Color(0x4D0B5D6B);
  static const BoxDecoration authenticatedHeaderDecoration = BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFFB8DBE2), Color(0xFF9ECBD6)],
    ),
  );
  static const double homeTileElevation = 3.5;
  static const Border headerBorder = Border(
    bottom: BorderSide(color: Color(0xFF9FC5D9), width: 1.2),
  );
  static const Color subtleSurface = Color(0xFFD6F0F4);

  // Decorative aqua-green glow for authenticated Driver and Provider pages.
  // Pure paint: no animation, network, heavy effects or fixed phone width.
  static const BoxDecoration pageGlow = BoxDecoration(
    gradient: RadialGradient(
      center: Alignment(-0.75, -0.85),
      radius: 1.65,
      colors: [
        Color(0xFFF7FFFD),
        Color(0xFFE1F9F5),
        Color(0xFFD4EAFD),
      ],
      stops: [0.0, 0.48, 1.0],
    ),
  );
  static const String appFontFamily = 'Roboto';
  static const TextStyle buttonTypography = TextStyle(
    fontFamily: appFontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w600,
  );

  static ThemeData get lightTheme {
    final colorScheme =
        ColorScheme.fromSeed(
          seedColor: primaryColor,
          brightness: Brightness.light,
        ).copyWith(
          primary: primaryColor,
          secondary: secondaryColor,
          surface: surfaceColor,
          surfaceContainerLowest: surfaceColor,
          surfaceContainerLow: const Color(0xFFF5FAFF),
          surfaceContainer: pageColor,
          surfaceContainerHigh: subtleSurface,
          outlineVariant: const Color(0xFFBDD7EC),
        );

    // One type scale for every route. All screens inherit the same Roboto
    // family, while page headings, sections and controls have clear roles.
    final baseType = ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      fontFamily: appFontFamily,
    ).textTheme;

    return ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      fontFamily: appFontFamily,
      textTheme: baseType.copyWith(
        headlineLarge: baseType.headlineLarge?.copyWith(
          fontSize: 28,
          fontWeight: FontWeight.w700,
        ),
        headlineMedium: baseType.headlineMedium?.copyWith(
          fontSize: 26,
          fontWeight: FontWeight.w700,
        ),
        headlineSmall: baseType.headlineSmall?.copyWith(
          fontSize: 24,
          fontWeight: FontWeight.w700,
        ),
        titleLarge: baseType.titleLarge?.copyWith(
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
        titleMedium: baseType.titleMedium?.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
        titleSmall: baseType.titleSmall?.copyWith(
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
        bodyLarge: baseType.bodyLarge?.copyWith(fontSize: 16),
        bodyMedium: baseType.bodyMedium?.copyWith(fontSize: 15),
        labelLarge: baseType.labelLarge?.copyWith(
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
        labelMedium: baseType.labelMedium?.copyWith(
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
      scaffoldBackgroundColor: pageColor,
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        backgroundColor: pageColor,
        surfaceTintColor: Colors.transparent,
        foregroundColor: Color(0xFF17373C),
        titleTextStyle: TextStyle(
          fontFamily: appFontFamily,
          fontSize: 20,
          fontWeight: FontWeight.w700,
          color: Color(0xFF17373C),
        ),
      ),
      cardTheme: CardThemeData(
        color: surfaceColor,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: const EdgeInsets.only(bottom: 12),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: Color(0xFFBDD7EC)),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surfaceColor,
        indicatorColor: subtleSurface,
        elevation: 0,
      ),
      dividerTheme: const DividerThemeData(
        color: Color(0xFFBDD7EC),
        thickness: 1,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size.fromHeight(52),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          textStyle: buttonTypography,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          textStyle: buttonTypography,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 48),
          textStyle: buttonTypography,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          minimumSize: const Size(48, 48),
          textStyle: buttonTypography,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceColor,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 16,
        ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }
}
