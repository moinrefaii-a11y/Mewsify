import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../services/palette_service.dart';

/// Premium "aurora / mesh gradient" background, rendered by a GPU
/// fragment shader (`shaders/flowing_gradient.frag`).
///
/// Unlike the old CPU/engine blur approach, the entire effect — the soft
/// blob falloff that used to require a full-screen Gaussian blur — is
/// computed on the GPU in a single pass. That's why it can look premium
/// AND stay smooth on mid-range Android phones under Impeller.
///
/// The shader is loaded once and cached process-wide; the widget just
/// feeds it a time uniform (via a Ticker) plus the album-art palette.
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
  ui.FragmentShader? _shader;
  late final Ticker _ticker;
  double _seconds = 0.0;

  // Process-wide cache so re-opening the player doesn't reload/recompile
  // the shader program.
  static ui.FragmentProgram? _program;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      setState(() => _seconds = elapsed.inMilliseconds / 1000.0);
    });
    _loadShader();
  }

  Future<void> _loadShader() async {
    try {
      _program ??=
          await ui.FragmentProgram.fromAsset('shaders/flowing_gradient.frag');
      if (!mounted) return;
      setState(() => _shader = _program!.fragmentShader());
      _ticker.start();
    } catch (_) {
      // If the shader fails to load (unsupported device / build issue),
      // we simply render the base color — the caller's AnimatedSwitcher
      // still shows a clean solid background, never a crash.
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    if (shader == null) {
      return ColoredBox(color: widget.base);
    }
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: _ShaderPainter(
          shader: shader,
          seconds: _seconds,
          palette: widget.palette,
          base: widget.base,
        ),
      ),
    );
  }
}

class _ShaderPainter extends CustomPainter {
  final ui.FragmentShader shader;
  final double seconds;
  final MelodyPalette palette;
  final Color base;

  _ShaderPainter({
    required this.shader,
    required this.seconds,
    required this.palette,
    required this.base,
  });

  /// Enrich a palette color: push saturation/lightness so even a mono
  /// cover yields vivid flow, and hue-shift derivatives for variety.
  Color _enrich(Color c, double hueShift) {
    final hsl = HSLColor.fromColor(c);
    return hsl
        .withHue((hsl.hue + hueShift) % 360)
        .withSaturation((hsl.saturation * 0.9 + 0.25).clamp(0.0, 1.0))
        .withLightness((hsl.lightness * 0.8 + 0.18).clamp(0.0, 0.72))
        .toColor();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c0 = _enrich(palette.primary, 0);
    final c1 = _enrich(palette.secondary, 0);
    final c2 = _enrich(palette.primary, 38);

    // Uniform order must match the .frag declaration exactly:
    // uSize(2), uTime(1), uColor0(3), uColor1(3), uColor2(3), uBase(3).
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, seconds)
      ..setFloat(3, c0.r)
      ..setFloat(4, c0.g)
      ..setFloat(5, c0.b)
      ..setFloat(6, c1.r)
      ..setFloat(7, c1.g)
      ..setFloat(8, c1.b)
      ..setFloat(9, c2.r)
      ..setFloat(10, c2.g)
      ..setFloat(11, c2.b)
      ..setFloat(12, base.r)
      ..setFloat(13, base.g)
      ..setFloat(14, base.b);

    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(_ShaderPainter old) =>
      old.seconds != seconds ||
      old.palette != palette ||
      old.base != base;
}
