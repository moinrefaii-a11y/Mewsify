import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/palette_service.dart';

/// Premium "aurora / mesh gradient" background.
///
/// Several soft color blobs — derived from the current track's album-art
/// palette — drift across one another on slow Lissajous paths, so the
/// whole Now Playing screen breathes with living color (Apple Music /
/// Spotify Canvas vibe) without the cost or risk of a real looping video.
///
/// One [AnimationController] drives everything; the blobs are painted as
/// additive radial gradients on a [CustomPainter] and softened with a
/// single blur pass — all GPU-friendly.
class FlowingGradient extends StatefulWidget {
  final MelodyPalette palette;

  /// The page background the gradient sits over / fades into.
  final Color base;

  const FlowingGradient({
    super.key,
    required this.palette,
    required this.base,
  });

  @override
  State<FlowingGradient> createState() => _FlowingGradientState();
}

class _FlowingGradientState extends State<FlowingGradient>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    // Long, non-looping-feeling cycle so it never looks like it "resets".
    duration: const Duration(seconds: 40),
  )..repeat();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  /// Build the blob palette: the two extracted colors plus two hue-shifted
  /// derivatives, so even a mono album cover yields a rich multi-color
  /// flow. Saturation/lightness are nudged so the result reads vivid but
  /// not neon.
  List<Color> _colors() {
    Color enrich(Color c, double hueShift) {
      final hsl = HSLColor.fromColor(c);
      return hsl
          .withHue((hsl.hue + hueShift) % 360)
          .withSaturation((hsl.saturation * 0.9 + 0.25).clamp(0.0, 1.0))
          .withLightness((hsl.lightness * 0.8 + 0.18).clamp(0.0, 0.72))
          .toColor();
    }

    final p = widget.palette.primary;
    final s = widget.palette.secondary;
    // Three blobs (down from four): fewer full-screen blend passes per
    // frame, still enough color variety to read as a rich mesh.
    return [
      enrich(p, 0),
      enrich(s, 0),
      enrich(p, 38),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final colors = _colors();
    // NOTE: deliberately NO ImageFiltered blur here. A full-screen
    // Gaussian blur re-run on every animation frame saturates the GPU and
    // makes the whole app (mini player, transitions, scrolling) stutter.
    // The blobs already fade to transparent at their edges via the radial
    // gradient, so they melt together smoothly with zero blur cost.
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) {
          return CustomPaint(
            size: Size.infinite,
            painter: _FlowPainter(
              t: _ctrl.value,
              colors: colors,
              base: widget.base,
            ),
          );
        },
      ),
    );
  }
}

class _FlowPainter extends CustomPainter {
  final double t; // 0..1 animation phase
  final List<Color> colors;
  final Color base;

  _FlowPainter({required this.t, required this.colors, required this.base});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    // Solid base so the blend has something to sit on and edges stay dark.
    canvas.drawRect(rect, Paint()..color = base);

    const tau = 2 * math.pi;
    // Each blob gets its own drift frequency + phase so their paths never
    // line up — the flow looks organic, never synchronized.
    final specs = <List<double>>[
      // [ampX, ampY, freqX, freqY, phase, radiusFactor]
      [0.34, 0.30, 1.0, 1.3, 0.0, 0.95],
      [0.32, 0.34, 1.3, 0.9, 0.6, 0.90],
      [0.30, 0.28, 0.8, 1.1, 1.7, 0.85],
      [0.33, 0.31, 1.1, 0.7, 2.6, 1.00],
    ];

    for (var i = 0; i < colors.length && i < specs.length; i++) {
      final s = specs[i];
      final cx = size.width *
          (0.5 + s[0] * math.sin(tau * (t * s[2] + 1) + s[4]));
      final cy = size.height *
          (0.5 + s[1] * math.cos(tau * (t * s[3] + 1) + s[4]));
      final radius = size.longestSide * s[5];

      final shader = RadialGradient(
        colors: [
          colors[i].withValues(alpha: 0.55),
          colors[i].withValues(alpha: 0.0),
        ],
      ).createShader(
        Rect.fromCircle(center: Offset(cx, cy), radius: radius),
      );

      canvas.drawRect(
        rect,
        Paint()
          ..shader = shader
          // Screen blend adds light where blobs overlap — the signature
          // glow of a mesh/aurora gradient.
          ..blendMode = BlendMode.screen,
      );
    }
  }

  @override
  bool shouldRepaint(_FlowPainter old) =>
      old.t != t || old.colors != colors || old.base != base;
}
