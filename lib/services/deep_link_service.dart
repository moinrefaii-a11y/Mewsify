import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';

import '../data/sources/youtube_source.dart';
import 'playback_controller.dart';

/// Receives links sent to the app by the OS (Android intent filter for
/// youtube.com / youtu.be / mewsify://) and routes them to playback.
///
/// Handles two cases:
///   1. Cold start — app launched by tapping a link. We grab
///      `getInitialAppLink()` and play that track once the audio
///      handler is ready.
///   2. Warm — app was already running and the user tapped a link.
///      We listen on `uriLinkStream` and play immediately.
class DeepLinkService {
  DeepLinkService(this._audio, this._yt);

  final PlaybackController _audio;
  final YouTubeSource _yt;
  final AppLinks _appLinks = AppLinks();
  StreamSubscription? _sub;

  Future<void> start() async {
    // Handle a cold-start link, then subscribe for hot-start ones.
    try {
      final initial = await _appLinks.getInitialLink();
      if (initial != null) {
        await _handle(initial);
      }
    } catch (e) {
      debugPrint('[DeepLink] initial: $e');
    }

    _sub?.cancel();
    _sub = _appLinks.uriLinkStream.listen((uri) async {
      try {
        await _handle(uri);
      } catch (e) {
        debugPrint('[DeepLink] $uri: $e');
      }
    });
  }

  Future<void> _handle(Uri uri) async {
    debugPrint('[DeepLink] received $uri');
    final videoId = _extractVideoId(uri);
    if (videoId == null) return;
    final track = await _yt.getTrack(videoId);
    await _audio.playWithAutoplay(track);
  }

  static final _videoIdPattern = RegExp(r'^[A-Za-z0-9_-]{11}$');

  String? _validVideoId(String? candidate) {
    return candidate != null && _videoIdPattern.hasMatch(candidate)
        ? candidate
        : null;
  }

  bool _isYouTubeHost(String host) {
    final normalized = host.toLowerCase();
    return normalized == 'youtube.com' || normalized.endsWith('.youtube.com');
  }

  String? _extractVideoId(Uri uri) {
    if (uri.scheme == 'mewsify') {
      final segments = uri.pathSegments;
      if ((uri.host == 'track' || uri.host == 'video') &&
          segments.length == 1) {
        return _validVideoId(segments.single);
      }
      if (uri.host.isEmpty &&
          segments.length == 2 &&
          (segments.first == 'track' || segments.first == 'video')) {
        return _validVideoId(segments.last);
      }
      return null;
    }

    if (uri.scheme != 'https') return null;
    if (_isYouTubeHost(uri.host)) {
      final watchId = _validVideoId(uri.queryParameters['v']);
      if (watchId != null) return watchId;
      final shortsIndex = uri.pathSegments.indexOf('shorts');
      if (shortsIndex >= 0 && shortsIndex + 1 < uri.pathSegments.length) {
        return _validVideoId(uri.pathSegments[shortsIndex + 1]);
      }
    }
    if (uri.host.toLowerCase() == 'youtu.be' && uri.pathSegments.isNotEmpty) {
      return _validVideoId(uri.pathSegments.first);
    }
    return null;
  }

  void dispose() => _sub?.cancel();
}
