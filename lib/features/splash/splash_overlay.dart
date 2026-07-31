import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';

/// Music-themed launch splash: a circular audio visualizer pulses and
/// rotates around the app logo, like sound radiating from the disc.
///
/// One AnimationController drives everything (2.8 s). The visualizer is
/// a single CustomPaint inside a RepaintBoundary — ~44 simple bars, so
/// it stays smooth on real hardware. Background is a static radial
/// gradient (no per-frame cost) matching the native splash colour so
/// there's no flash on handoff.
///
///   0.00–0.55s  Logo disc springs in; visualizer bars grow from center.
///   0.30–2.30s  Visualizer pulses + slowly rotates (the "alive" phase).
///   0.45–0.80s  Wordmark rises + fades in.
///   0.65–0.95s  Tagline fades in.
///   2.35–2.80s  Everything dissolves to reveal the app.
class SplashOverlay extends StatefulWidget {
  final Widget child;
  const SplashOverlay({super.key, required this.child});

  @override
  State<SplashOverlay> createState() => _SplashOverlayState();
}

class _SplashOverlayState extends State<SplashOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2800),
  );

  late final Animation<double> _discScale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(begin: 0.5, end: 1.06)
          .chain(CurveTween(curve: Curves.easeOutBack)),
      weight: 55,
    ),
    TweenSequenceItem(
      tween:
          Tween(begin: 1.06, end: 1.0).chain(CurveTween(curve: Curves.easeOut)),
      weight: 25,
    ),
    TweenSequenceItem(tween: ConstantTween(1.0), weight: 100),
  ]).animate(_c);

  late final Animation<double> _appear = CurvedAnimation(
      parent: _c, curve: const Interval(0.0, 0.30, curve: Curves.easeOut));
  late final Animation<double> _wordFade =
      CurvedAnimation(parent: _c, curve: const Interval(0.16, 0.34));
  late final Animation<double> _wordRise = Tween<double>(begin: 20, end: 0)
      .animate(CurvedAnimation(
          parent: _c,
          curve: const Interval(0.16, 0.36, curve: Curves.easeOutCubic)));
  late final Animation<double> _tagFade =
      CurvedAnimation(parent: _c, curve: const Interval(0.24, 0.42));
  late final Animation<double> _fadeOut = Tween<double>(begin: 1, end: 0)
      .animate(CurvedAnimation(
          parent: _c, curve: const Interval(0.84, 1.0, curve: Curves.easeIn)));

  bool _done = false;
  bool _motionPreferenceKnown = false;
  bool _nativeSplashRemoved = false;
  bool _animationStarted = false;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      FlutterNativeSplash.remove();
      if (!mounted) return;
      _nativeSplashRemoved = true;
      _startAfterNativeHandoff();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ??
        WidgetsBinding.instance.platformDispatcher.accessibilityFeatures
            .disableAnimations;
    _motionPreferenceKnown = true;
    _startAfterNativeHandoff();
  }

  void _startAfterNativeHandoff() {
    if (!_nativeSplashRemoved ||
        !_motionPreferenceKnown ||
        _animationStarted ||
        _done) {
      return;
    }
    _animationStarted = true;
    if (_reduceMotion) {
      setState(() => _done = true);
      return;
    }
    _c.forward().whenComplete(() {
      if (mounted) setState(() => _done = true);
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return widget.child;
    return Stack(
      children: [
        widget.child,
        Positioned.fill(
          child: AbsorbPointer(
            child: FadeTransition(
              opacity: _fadeOut,
              child: RepaintBoundary(
                // Material ancestor gives Text a proper style context —
                // without it the labels render with the yellow debug
                // double-underline.
                child: Material(
                  color: const Color(0xFF050707),
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      gradient: RadialGradient(
                        center: Alignment(0, -0.1),
                        radius: 1.3,
                        colors: [Color(0xFF14201B), Color(0xFF050707)],
                      ),
                    ),
                    child: SizedBox.expand(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Spacer(flex: 3),
                          // Visualizer + logo.
                          SizedBox(
                            width: 260,
                            height: 260,
                            child: AnimatedBuilder(
                              animation: _c,
                              builder: (context, child) {
                                return Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    CustomPaint(
                                      size: const Size(260, 260),
                                      painter: _VisualizerPainter(
                                        phase: _c.value,
                                        appear: _appear.value,
                                      ),
                                    ),
                                    Transform.scale(
                                      scale: _discScale.value,
                                      child: child,
                                    ),
                                  ],
                                );
                              },
                              child: _LogoDisc(),
                            ),
                          ),
                          const SizedBox(height: 30),
                          AnimatedBuilder(
                            animation: _c,
                            builder: (_, __) => Opacity(
                              opacity: _wordFade.value,
                              child: Transform.translate(
                                offset: Offset(0, _wordRise.value),
                                child: const Text(
                                  'MewSify',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 36,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.5,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          AnimatedBuilder(
                            animation: _c,
                            builder: (_, __) => Opacity(
                              opacity: _tagFade.value,
                              child: const Text(
                                'YOUR MUSIC · YOUR VIBE',
                                style: TextStyle(
                                  color: Color(0x80FFFFFF),
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 3.2,
                                ),
                              ),
                            ),
                          ),
                          const Spacer(flex: 3),
                          AnimatedBuilder(
                            animation: _c,
                            builder: (_, __) => Opacity(
                              opacity: _tagFade.value * 0.9,
                              child: const _Credit(),
                            ),
                          ),
                          const SizedBox(height: 44),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The centre logo — glossy gradient disc with the app icon.
class _LogoDisc extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 104,
      height: 104,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const LinearGradient(
          colors: [Color(0xFF1DE97C), Color(0xFF0AA0AF)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF1DE97C).withValues(alpha: 0.45),
            blurRadius: 40,
            spreadRadius: -4,
          ),
        ],
      ),
      child: ClipOval(
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: ClipOval(
            child: Image.asset(
              'assets/images/app_icon.png',
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(
                Icons.graphic_eq_rounded,
                color: Colors.white,
                size: 44,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Circular audio-visualizer: bars arranged radially around the centre,
/// each pulsing on a phase-shifted sine wave so the ring looks like a
/// living sound meter that slowly rotates. Colour fades green→teal
/// around the ring.
class _VisualizerPainter extends CustomPainter {
  final double phase; // 0..1 controller value
  final double appear; // 0..1 grow-in factor
  _VisualizerPainter({required this.phase, required this.appear});

  static const _barCount = 44;

  @override
  void paint(Canvas canvas, Size size) {
    if (appear <= 0) return;
    final center = size.center(Offset.zero);
    const innerR = 60.0;
    final rotate = phase * 2 * math.pi * 0.5; // slow half-turn over the loop

    for (var i = 0; i < _barCount; i++) {
      final frac = i / _barCount;
      final angle = frac * 2 * math.pi + rotate;

      // Pulse: each bar has its own phase so the ring "waves".
      final wave = math.sin(phase * 2 * math.pi * 2 + i * 0.5);
      final amp = (0.5 + 0.5 * wave); // 0..1
      final barLen = (12 + amp * 30) * appear;

      final cosA = math.cos(angle);
      final sinA = math.sin(angle);
      final p1 = Offset(center.dx + cosA * innerR, center.dy + sinA * innerR);
      final p2 = Offset(
        center.dx + cosA * (innerR + barLen),
        center.dy + sinA * (innerR + barLen),
      );

      // Green→teal gradient around the ring, brighter on taller bars.
      final color = Color.lerp(
        const Color(0xFF0AA0AF),
        const Color(0xFF1DE97C),
        amp,
      )!
          .withValues(alpha: (0.35 + amp * 0.55) * appear);

      final paint = Paint()
        ..color = color
        ..strokeWidth = 3.2
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(p1, p2, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _VisualizerPainter old) =>
      old.phase != phase || old.appear != appear;
}

class _Credit extends StatelessWidget {
  const _Credit();

  @override
  Widget build(BuildContext context) {
    return const Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('Created with ',
            style: TextStyle(color: Colors.white38, fontSize: 12)),
        Text('❤️', style: TextStyle(fontSize: 12)),
        Text(' by ', style: TextStyle(color: Colors.white38, fontSize: 12)),
        Text('MOIN',
            style: TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.5)),
      ],
    );
  }
}
