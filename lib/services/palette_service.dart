import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:palette_generator/palette_generator.dart';

/// Extracts dominant colors from album art for the Spotify-style
/// gradient player background. Results are cached in-memory keyed by
/// the artwork URL so the same lookup doesn't repeat for every rebuild.
class PaletteService {
  PaletteService._();
  static final PaletteService instance = PaletteService._();

  final Map<String, MelodyPalette> _cache = {};

  /// In-flight extractions keyed by URL. Palette quantization runs on the
  /// root isolate (dart:ui image decoding is bound there), so it's the most
  /// expensive main-thread work in this service. Deduping means rapid track
  /// changes / rebuilds for the same art trigger the quantization once
  /// instead of stacking several passes back-to-back and janking the UI.
  final Map<String, Future<MelodyPalette>> _inFlight = {};

  static const _fallback = MelodyPalette(
    primary: Color(0xFF1A1A1D),
    secondary: Color(0xFF0F0F10),
    text: Colors.white,
  );

  Future<MelodyPalette> getPalette(String url) {
    final cached = _cache[url];
    if (cached != null) return Future.value(cached);
    final inFlight = _inFlight[url];
    if (inFlight != null) return inFlight;

    final future = _extract(url);
    _inFlight[url] = future;
    return future.whenComplete(() => _inFlight.remove(url));
  }

  Future<MelodyPalette> _extract(String url) async {
    try {
      final provider = CachedNetworkImageProvider(url);
      final palette = await PaletteGenerator.fromImageProvider(
        provider,
        size: const Size(80, 80),
        maximumColorCount: 12,
      );

      final dominant = palette.dominantColor?.color;
      final dark = palette.darkVibrantColor?.color ??
          palette.darkMutedColor?.color ??
          palette.dominantColor?.color;

      if (dominant == null) {
        _cache[url] = _fallback;
        return _fallback;
      }

      final result = MelodyPalette(
        primary: dominant,
        secondary: dark ?? dominant,
        text: _isLight(dominant) ? Colors.black87 : Colors.white,
      );
      _cache[url] = result;
      return result;
    } catch (_) {
      return _fallback;
    }
  }

  /// Approximate luminance check to pick readable text color.
  bool _isLight(Color c) {
    final lum = (0.299 * c.r + 0.587 * c.g + 0.114 * c.b);
    return lum > 0.6;
  }
}

class MelodyPalette {
  final Color primary;
  final Color secondary;
  final Color text;
  const MelodyPalette({
    required this.primary,
    required this.secondary,
    required this.text,
  });

  // Value equality so the palette can be used as a widget ValueKey
  // without spuriously restarting animations on rebuild (two palettes
  // with the same colors are the same key).
  @override
  bool operator ==(Object other) =>
      other is MelodyPalette &&
      other.primary == primary &&
      other.secondary == secondary &&
      other.text == text;

  @override
  int get hashCode => Object.hash(primary, secondary, text);
}
