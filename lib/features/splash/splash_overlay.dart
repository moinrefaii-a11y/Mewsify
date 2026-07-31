import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';

/// A short branded handoff after the instant native splash. The app builds
/// underneath while only two finite opacity/slide transitions run; there is no
/// blur, shader, custom painter, network image, or looping animation.
class SplashOverlay extends StatefulWidget {
  const SplashOverlay({super.key, required this.child});

  final Widget child;

  @override
  State<SplashOverlay> createState() => _SplashOverlayState();
}

class _SplashOverlayState extends State<SplashOverlay> {
  Timer? _exitTimer;
  bool _entered = false;
  bool _fading = false;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      FlutterNativeSplash.remove();
      if (!mounted) return;
      final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ??
          WidgetsBinding.instance.platformDispatcher.accessibilityFeatures
              .disableAnimations;
      if (!reduceMotion) setState(() => _entered = true);
      _exitTimer = Timer(const Duration(milliseconds: 760), () {
        if (!mounted) return;
        if (reduceMotion) {
          setState(() => _done = true);
        } else {
          setState(() => _fading = true);
        }
      });
    });
  }

  @override
  void dispose() {
    _exitTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return widget.child;
    return Stack(
      children: [
        TickerMode(enabled: false, child: widget.child),
        Positioned.fill(
          child: AbsorbPointer(
            child: AnimatedOpacity(
              opacity: _fading ? 0 : 1,
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOut,
              onEnd: () {
                if (_fading && mounted) setState(() => _done = true);
              },
              child: _BrandedIntro(entered: _entered),
            ),
          ),
        ),
      ],
    );
  }
}

class _BrandedIntro extends StatelessWidget {
  const _BrandedIntro({required this.entered});

  final bool entered;

  @override
  Widget build(BuildContext context) {
    final visible = entered || MediaQuery.disableAnimationsOf(context);
    return Material(
      color: const Color(0xFF070A09),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: RadialGradient(
            center: Alignment(0, -0.18),
            radius: 1.2,
            colors: [Color(0xFF173128), Color(0xFF070A09)],
          ),
        ),
        child: SafeArea(
          child: Column(
            children: [
              const Spacer(flex: 3),
              AnimatedSlide(
                offset: visible ? Offset.zero : const Offset(0, 0.04),
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOutCubic,
                child: AnimatedOpacity(
                  opacity: visible ? 1 : 0,
                  duration: const Duration(milliseconds: 260),
                  child: Column(
                    children: [
                      Container(
                        width: 108,
                        height: 108,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [Color(0xFF1ED760), Color(0xFF0AA0AF)],
                          ),
                          borderRadius: BorderRadius.circular(32),
                          border: Border.all(color: Colors.white24),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x551ED760),
                              blurRadius: 26,
                              offset: Offset(0, 10),
                            ),
                          ],
                        ),
                        child: Image.asset(
                          'assets/images/app_icon_foreground.png',
                          cacheWidth: 216,
                          filterQuality: FilterQuality.medium,
                          errorBuilder: (_, __, ___) => const Icon(
                            Icons.graphic_eq_rounded,
                            color: Colors.white,
                            size: 56,
                          ),
                        ),
                      ),
                      const SizedBox(height: 28),
                      const Text(
                        'MewSify',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 36,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -1,
                        ),
                      ),
                      const SizedBox(height: 9),
                      const Text(
                        'YOUR MUSIC  •  YOUR VIBE',
                        style: TextStyle(
                          color: Color(0xA6FFFFFF),
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 2.6,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(flex: 3),
              const Text(
                'Created by',
                style: TextStyle(color: Colors.white54, fontSize: 11),
              ),
              const SizedBox(height: 4),
              const Text(
                'MOIN',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 2.4,
                ),
              ),
              const SizedBox(height: 30),
            ],
          ),
        ),
      ),
    );
  }
}
