import 'package:flutter/material.dart';

/// App Theme with modern, minimalist Obsidian & Slate palette.
class AppTheme {
  // Deep Obsidian Canvas Base
  static const Color bg = Color(0xFF090D16);

  // Elevated Zinc & Slate Surfaces for cards & containers
  static const Color surface = Color(0xFF121724);
  static const Color surfaceAlt = Color(0xFF172033);
  static const Color surfaceHover = Color(0xFF1C273E);

  // Hairline borders
  static const Color border = Color(0xFF1E293B);
  static const Color borderSubtle = Color(0xFF151D2C);

  // Glassmorphism tokens
  static const Color glassSurface = Color(0x0FFFFFFF); // 6% white glass
  static const Color glassSurfaceAlt = Color(0x1AFFFFFF); // 10% white glass
  static const Color glassSurfaceActive = Color(0x1F3B82F6); // subtle accent glass
  static const Color glassBorder = Color(0x1AFFFFFF); // 10% white frost border
  static const Color glassBorderActive = Color(0x4D3B82F6); // 30% accent glass border

  // Button tokens
  static const Color buttonDark = Color(0xFF172033);
  static const Color buttonDarkBorder = Color(0xFF22304C);

  // Sleek Blue accents
  static const Color accent = Color(0xFF3B82F6); // Electric Slate Blue
  static const Color accentLight = Color(0xFF60A5FA); // Light Accent
  static const Color accentDark = Color(0xFF2563EB); // Deep Blue
  static const Color accentDim = Color(0xFF16233B); // Subtle Accent Container

  // Semantic Colors
  static const Color success = Color(0xFF10B981); // Emerald
  static const Color warning = Color(0xFFF59E0B); // Amber
  static const Color danger = Color(0xFFEF4444); // Rose Red

  // Typography for canvas & cards
  static const Color textPrimary = Color(0xFFF8FAFC); // Clean Pure White
  static const Color textSecondary = Color(0xFF94A3B8); // Slate Cool Grey
  static const Color textMuted = Color(0xFF64748B); // Muted Slate

  static const Color cardTextPrimary = Color(0xFFF8FAFC);
  static const Color cardTextSecondary = Color(0xFF94A3B8);

  static const LinearGradient primaryGradient = LinearGradient(
    colors: [Color(0xFF2563EB), Color(0xFF3B82F6)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const LinearGradient receiveGradient = LinearGradient(
    colors: [Color(0xFF1E293B), Color(0xFF334155)],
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
      cardTheme: const CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(12)),
          side: BorderSide(color: border, width: 1),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: border, width: 1),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        foregroundColor: textPrimary,
        centerTitle: false,
      ),
      textTheme: base.textTheme.apply(
        bodyColor: textPrimary,
        displayColor: textPrimary,
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: accent,
        linearTrackColor: surfaceAlt,
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: Colors.white,
          elevation: 0,
          shadowColor: Colors.transparent,
          side: BorderSide.none,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: textPrimary,
          side: const BorderSide(color: border, width: 1),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 14),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: textSecondary,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 14),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: border,
        thickness: 1,
        space: 1,
      ),
      listTileTheme: const ListTileThemeData(
        iconColor: textSecondary,
        textColor: textPrimary,
      ),
    );
  }

  static ThemeData get light => dark;
}
