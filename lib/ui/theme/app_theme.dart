import 'package:flutter/material.dart';

/// App Theme with a modern, vibrant Purple Gradient design system.
class AppTheme {
  static const Color bg = Color(0xFF2A2D43);
  static const Color surface = Color(0xFF383354);
  static const Color surfaceAlt = Color(0xFF2E2A47);
  static const Color accent = Color(0xFFA855F7); // Vibrant Purple
  static const Color accentLight = Color(0xFFC084FC); // Soft Neon Lilac
  static const Color accentDark = Color(0xFF7C3AED); // Royal Purple
  static const Color accentDim = Color(0xFF584F7C); // Elevated Purple Surface
  static const Color textPrimary = Color(0xFFF3F0FF);
  static const Color textSecondary = Color(0xFF9E95B8);
  static const Color danger = Color(0xFFF43F5E);

  static const LinearGradient primaryGradient = LinearGradient(
    colors: [Color(0xFF7C3AED), Color(0xFFA855F7), Color(0xFFC084FC)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const LinearGradient receiveGradient = LinearGradient(
    colors: [Color(0xFF6366F1), Color(0xFF8B5CF6), Color(0xFFEC4899)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static ThemeData get dark {
    final base = ThemeData.dark(useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: bg,
      colorScheme: base.colorScheme.copyWith(
        primary: accent,
        secondary: accentLight,
        surface: surface,
        error: danger,
      ),
      cardColor: surface,
      appBarTheme: const AppBarTheme(
        backgroundColor: bg,
        elevation: 0,
        foregroundColor: textPrimary,
        centerTitle: false,
      ),
      textTheme: base.textTheme.apply(
        bodyColor: textPrimary,
        displayColor: textPrimary,
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: accentLight,
        linearTrackColor: surfaceAlt,
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: accentDark,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          textStyle: const TextStyle(fontWeight: FontWeight.bold),
        ),
      ),
      listTileTheme: const ListTileThemeData(iconColor: textSecondary),
    );
  }
}
