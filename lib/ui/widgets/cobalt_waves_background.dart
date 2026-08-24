import 'package:flutter/material.dart';
import '../theme/app_theme.dart';

/// Renders a modern, minimalist dark canvas with a subtle ambient spotlight glow.
class CobaltWavesBackground extends StatelessWidget {
  const CobaltWavesBackground({super.key});

  @override
  Widget build(BuildContext context) {
    return const RepaintBoundary(
      child: CustomPaint(
        painter: _MinimalAmbientBackgroundPainter(),
        size: Size.infinite,
      ),
    );
  }
}

class _MinimalAmbientBackgroundPainter extends CustomPainter {
  const _MinimalAmbientBackgroundPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rect = Rect.fromLTWH(0, 0, w, h);

    // ── 1. Deep Obsidian Canvas Base ──────────────────────────────────────────
    final basePaint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          AppTheme.bg,
          Color(0xFF0C101B),
          Color(0xFF080B13),
        ],
      ).createShader(rect);
    canvas.drawRect(rect, basePaint);

    // ── 2. Subtle Top Ambient Spotlight Glow ──────────────────────────────────
    final topSpotlight = Paint()
      ..shader = RadialGradient(
        center: const Alignment(0.0, -0.9),
        radius: 0.95,
        colors: [
          AppTheme.accent.withValues(alpha: 0.08),
          AppTheme.accent.withValues(alpha: 0.02),
          Colors.transparent,
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, topSpotlight);

    // ── 3. Subtle Bottom Ambient Glow ─────────────────────────────────────────
    final bottomGlow = Paint()
      ..shader = RadialGradient(
        center: const Alignment(0.8, 1.0),
        radius: 0.8,
        colors: [
          const Color(0xFF1E293B).withValues(alpha: 0.12),
          Colors.transparent,
        ],
        stops: const [0.0, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, bottomGlow);
  }

  @override
  bool shouldRepaint(covariant _MinimalAmbientBackgroundPainter oldDelegate) =>
      false;
}
