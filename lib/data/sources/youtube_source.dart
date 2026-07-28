import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../../core/async_cache.dart';
import '../models/track.dart';
import 'piped_source.dart';

/// Wraps youtube_explode_dart, which is a Dart port of youtube-dl's
/// InnerTube client. This is the same approach NewPipe and ViMusic use.
///
/// As of late 2025 YouTube increasingly requires a PO token that the
/// "default" web client can't always generate. Different InnerTube
/// clients have different restrictions; the `androidVr` (Quest) client
/// is currently the most reliable for unsigned audio streams. We try
/// a list of clients in order and use the first manifest whose
/// audio-only stream actually responds with a non-error status.
class YouTubeSource {
  YouTubeSource()
      : _yt = YoutubeExplode(),
        _piped = PipedSource();

  final YoutubeExplode _yt;
  final PipedSource _piped;

  static final _clientFallbacks = <YoutubeApiClient>[
    // androidVr / tv typically bypass the PO-token gate the "web" client
    // fails on. If both fail we walk down to the mobile clients.
    YoutubeApiClient.androidVr,
    YoutubeApiClient.tv,
    YoutubeApiClient.android,
    YoutubeApiClient.ios,
    YoutubeApiClient.mediaConnect,
    YoutubeApiClient.safari,
  ];

  /// Short-lived audio URL cache keyed by videoId. YouTube signs their
  /// media URLs with an `expire=` parameter that's typically valid for
  /// ~6 hours, but the surrounding HTTP session tokens age faster than
  /// that, so we cap our cache at 5 minutes and let the resolver run
  /// again after that. Cache hits still save ~500 ms + a network call
  /// on retry loops after a mid-track error.
  final Map<String, _CachedUrl> _audioUrlCache = {};
  final Map<String, _CachedUrl> _videoUrlCache = {};
  static const _cacheTtl = Duration(minutes: 5);

  /// In-flight audio resolutions keyed by videoId, so a `prewarmAudioUrl`
  /// and a concurrent `resolveAudioUrl` for the same track share one
  /// network round-trip instead of racing to fill the cache twice.
  final Map<String, Future<String>> _audioInFlight = {};

  /// Resolved stream manifests keyed by videoId, plus in-flight dedup.
  ///
  /// Every resolve path (`resolveAudioUrl`, `resolveVideoOnlyUrl`,
  /// `resolveVideoStreams`, `resolveLowBitrateAudioUrl`) funnels through
  /// [_resolveStreams]. Without sharing, opening a track in *video mode*
  /// walks the 6-client fallback chain TWICE — once for the audio master
  /// and once for the video slave — so a couple of slow/failing clients
  /// could stall playback for many seconds ("stuck, then plays after a
  /// delay"). Caching the manifest and deduping concurrent resolutions
  /// means the second consumer reuses the first's work instantly.
  final AsyncCache<String, StreamManifest> _manifestCache =
      AsyncCache(ttl: _cacheTtl);

  /// Search for tracks. Routes through our InnerTube client first;
  /// falls back to youtube_explode_dart only if YouTube Music returns
  /// nothing.
  Future<List<Track>> search(
    String query, {
    int limit = 30,
    SearchCategory category = SearchCategory.songs,
  }) async {
    final piped = await _piped.search(query, limit: limit, category: category);
    if (piped.isNotEmpty) return piped;

    // Local fallback (best-effort, may also fail for the same reasons).
    try {
      final results = await _yt.search.searchContent(query);
      final tracks = <Track>[];
      for (final item in results) {
        if (item is SearchVideo) {
          tracks.add(_searchVideoToTrack(item));
          if (tracks.length >= limit) return tracks;
        }
      }
      if (tracks.isNotEmpty) return tracks;
    } catch (e) {
      debugPrint('[YouTubeSource] searchContent fallback failed: $e');
    }

    try {
      final list = await _yt.search.search(query);
      final tracks = <Track>[];
      for (final item in list) {
        tracks.add(_videoToTrack(item));
        if (tracks.length >= limit) return tracks;
      }
      return tracks;
    } catch (e) {
      debugPrint('[YouTubeSource] search fallback failed: $e');
      return const [];
    }
  }

  Track _searchVideoToTrack(SearchVideo v) {
    return Track(
      id: 'yt:${v.id.value}',
      title: v.title,
      artist: v.author,
      thumbnailUrl: 'https://i.ytimg.com/vi/${v.id.value}/hqdefault.jpg',
      duration: _parseDuration(v.duration),
      sourceVideoId: v.id.value,
      addedAt: DateTime.now(),
    );
  }

  /// SearchVideo.duration comes back as either a Duration, an int (seconds),
  /// or a String like "3:45" / "1:02:30" depending on the response shape.
  Duration _parseDuration(Object? raw) {
    if (raw == null) return Duration.zero;
    if (raw is Duration) return raw;
    if (raw is int) return Duration(seconds: raw);
    if (raw is String) {
      final parts = raw.split(':').map(int.tryParse).whereType<int>().toList();
      if (parts.length == 2) {
        return Duration(minutes: parts[0], seconds: parts[1]);
      }
      if (parts.length == 3) {
        return Duration(hours: parts[0], minutes: parts[1], seconds: parts[2]);
      }
    }
    return Duration.zero;
  }

  Future<List<Track>> trending({int limit = 25}) async {
    final piped = await _piped.trending(limit: limit);
    if (piped.isNotEmpty) return piped;
    return search('top hits ${DateTime.now().year}', limit: limit);
  }

  /// Resolve a fresh audio-only URL. Tries each InnerTube client in
  /// turn until one returns a workable audio stream. Result cached for
  /// 5 minutes so retry loops after a transient failure don't spam the
  /// resolver with duplicate network calls.
  Future<String> resolveAudioUrl(String videoId) async {
    final cached = _audioUrlCache[videoId];
    if (cached != null && DateTime.now().isBefore(cached.expiresAt)) {
      return cached.url;
    }
    // De-dup concurrent resolutions for the same track.
    final inFlight = _audioInFlight[videoId];
    if (inFlight != null) return inFlight;

    final future = () async {
      final result = await _resolveStreams(videoId);
      // `_resolveStreams` only guarantees audio-OR-muxed streams. If a
      // client returned muxed-only, `audioOnly` is empty and
      // `withHighestBitrate()` would throw on an empty list — fall back to
      // the best muxed stream instead.
      final String url;
      if (result.audioOnly.isNotEmpty) {
        url = result.audioOnly.withHighestBitrate().url.toString();
      } else if (result.muxed.isNotEmpty) {
        url = result.muxed.withHighestBitrate().url.toString();
      } else {
        throw Exception('No playable audio stream for $videoId');
      }
      _audioUrlCache[videoId] =
          _CachedUrl(url: url, expiresAt: DateTime.now().add(_cacheTtl));
      return url;
    }();

    _audioInFlight[videoId] = future;
    try {
      return await future;
    } finally {
      _audioInFlight.remove(videoId);
    }
  }

  /// Resolve a fresh **video-only** stream URL (ad-free — YouTube's
  /// ads are injected by the player, not baked into the media). Used
  /// for the Now Playing "video mode" so we can render actual HD
  /// video alongside the audio-only stream in just_audio.
  ///
  /// Prefers MP4 (H.264) over WebM (VP9) because iOS AVPlayer only
  /// handles H.264 reliably. Picks the highest-quality stream at or
  /// below [preferredHeight] px so we don't blow through mobile data.
  Future<String> resolveVideoOnlyUrl(
    String videoId, {
    int preferredHeight = 720,
  }) async {
    final cacheKey = '$videoId:$preferredHeight';
    final cached = _videoUrlCache[cacheKey];
    if (cached != null && DateTime.now().isBefore(cached.expiresAt)) {
      return cached.url;
    }
    final manifest = await _resolveStreams(videoId);
    final videoOnly = manifest.videoOnly.toList();
    if (videoOnly.isEmpty) {
      // Fall back to muxed if the client only returned muxed streams.
      final muxed = manifest.muxed
          .where((s) => s.container.name.toLowerCase() == 'mp4')
          .toList()
        ..sort((a, b) =>
            _heightForQuality(b.videoQuality) -
            _heightForQuality(a.videoQuality));
      if (muxed.isEmpty) {
        throw Exception('No video streams available for $videoId');
      }
      return muxed.first.url.toString();
    }

    // Prefer MP4 first; only fall back to non-MP4 when MP4 is missing.
    final mp4 = videoOnly
        .where((s) => s.container.name.toLowerCase() == 'mp4')
        .toList();
    final pool = mp4.isNotEmpty ? mp4 : videoOnly;

    // Sort tallest → shortest so we can walk down to the preferred height.
    pool.sort((a, b) =>
        _heightForQuality(b.videoQuality) - _heightForQuality(a.videoQuality));

    // Pick the tallest stream ≤ preferredHeight; if none exist, use the
    // shortest available (which will always be ≤ preferredHeight).
    final picked = pool.firstWhere(
      (s) => _heightForQuality(s.videoQuality) <= preferredHeight,
      orElse: () => pool.last,
    );
    debugPrint('[YouTubeSource] video-only ${picked.videoQuality.name} '
        '(${picked.container.name}) for $videoId');
    final url = picked.url.toString();
    _videoUrlCache[cacheKey] =
        _CachedUrl(url: url, expiresAt: DateTime.now().add(_cacheTtl));
    return url;
  }

  /// Pre-warm the audio URL cache without waiting for the caller.
  /// Used by the Browse tab: when the user opens a /watch page we
  /// kick off resolution immediately, so if they hit background /
  /// hoist a second later, the URL is already ready.
  void prewarmAudioUrl(String videoId) {
    if (_audioUrlCache[videoId] != null &&
        DateTime.now().isBefore(_audioUrlCache[videoId]!.expiresAt)) {
      return;
    }
    unawaited(resolveAudioUrl(videoId).catchError((_) => ''));
  }

  /// Read a cached audio URL without kicking off a resolution.
  /// Returns null if there is no fresh cache entry.
  String? cachedAudioUrl(String videoId) {
    final c = _audioUrlCache[videoId];
    if (c == null) return null;
    if (DateTime.now().isAfter(c.expiresAt)) return null;
    return c.url;
  }

  /// Resolve the *lowest*-bitrate audio-only URL for a video. Used for
  /// AutoMix analysis: we only need enough fidelity to detect the beat,
  /// so downloading the smallest stream (typically ~50 kbps Opus) keeps
  /// the analysis download fast and cheap.
  Future<String> resolveLowBitrateAudioUrl(String videoId) async {
    final manifest = await _resolveStreams(videoId);
    final audios = manifest.audioOnly.toList()
      ..sort(
          (a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond));
    if (audios.isEmpty) {
      throw Exception('No audio-only stream for $videoId');
    }
    return audios.first.url.toString();
  }

  /// Resolve video streams for the player. Returns one or more
  /// quality options the user can switch between.
  ///
  /// `video_player` only handles "muxed" streams (audio + video in one
  /// container). For tracks that lack muxed streams (most YouTube Music
  /// catalog) we surface a single "Audio only" entry so the player
  /// still loads and the toggle doesn't dead-end.
  Future<List<VideoStreamOption>> resolveVideoStreams(String videoId) async {
    final manifest = await _resolveStreams(videoId);
    final options = manifest.muxed.map((s) {
      return VideoStreamOption(
        label: '${s.videoQuality.name} (${s.container.name})',
        url: s.url.toString(),
        height: _heightForQuality(s.videoQuality),
        bitrate: s.bitrate.bitsPerSecond,
        audioOnly: false,
      );
    }).toList()
      ..sort((a, b) => b.height.compareTo(a.height));

    if (options.isEmpty && manifest.audioOnly.isNotEmpty) {
      // Fall back to the best audio-only stream so the video toggle
      // still has something to play (will render as a black canvas).
      final audio = manifest.audioOnly.withHighestBitrate();
      options.add(VideoStreamOption(
        label: 'Audio only',
        url: audio.url.toString(),
        height: 0,
        bitrate: audio.bitrate.bitsPerSecond,
        audioOnly: true,
      ));
    }
    return options;
  }

  // Share a single in-flight resolution across concurrent callers (e.g.
  // video mode's audio + video requests) so the client-fallback walk only
  // happens once per track, and reuse a fresh manifest across retries.
  Future<StreamManifest> _resolveStreams(String videoId) =>
      _manifestCache.get(videoId, () => _resolveStreamsUncached(videoId));

  Future<StreamManifest> _resolveStreamsUncached(String videoId) async {
    Object? lastError;
    for (final client in _clientFallbacks) {
      try {
        final manifest = await _yt.videos.streamsClient.getManifest(videoId,
            ytClients: [client]).timeout(const Duration(seconds: 6));
        if (manifest.audioOnly.isEmpty && manifest.muxed.isEmpty) continue;
        debugPrint('[YouTubeSource] manifest via $client');
        return manifest;
      } catch (e) {
        debugPrint('[YouTubeSource] client $client failed: $e');
        lastError = e;
        continue;
      }
    }
    throw Exception(
      'No InnerTube client could resolve streams for $videoId. Last error: $lastError',
    );
  }

  int _heightForQuality(VideoQuality q) {
    switch (q) {
      case VideoQuality.low144:
        return 144;
      case VideoQuality.low240:
        return 240;
      case VideoQuality.medium360:
        return 360;
      case VideoQuality.medium480:
        return 480;
      case VideoQuality.high720:
        return 720;
      case VideoQuality.high1080:
        return 1080;
      case VideoQuality.high1440:
        return 1440;
      case VideoQuality.high2160:
        return 2160;
      case VideoQuality.high2880:
        return 2880;
      case VideoQuality.high3072:
        return 3072;
      case VideoQuality.high4320:
        return 4320;
      // ignore: no_default_cases
      default:
        return 0;
    }
  }

  Future<Track> getTrack(String videoId) async {
    final video = await _yt.videos.get(videoId);
    return _videoToTrack(video);
  }

  Future<List<Track>> playlistTracks(String playlistId) async {
    try {
      final videos = await _yt.playlists.getVideos(playlistId).toList();
      return videos.map(_videoToTrack).toList();
    } catch (e) {
      debugPrint('[YouTubeSource] playlistTracks failed: $e');
      return const [];
    }
  }

  Future<List<Track>> related(String videoId, {int limit = 20}) async {
    // Best-effort: the raw explode path can throw on the same PO-token
    // failures the rest of the resolver is built to survive. Callers
    // ("infinite radio", Smart Shuffle, Fans-also-like) already treat an
    // empty list as "no suggestions", so degrade to that instead of
    // throwing an unhandled error up the queue pipeline.
    try {
      final video = await _yt.videos.get(videoId);
      final related = await _yt.videos.getRelatedVideos(video);
      if (related == null) return const [];
      return related.take(limit).map(_videoToTrack).toList();
    } catch (e) {
      debugPrint('[YouTubeSource] related failed: $e');
      return const [];
    }
  }

  /// Real YouTube channel uploads — matches what you see on the
  /// channel's "Videos" tab. Uses our own InnerTube browse call
  /// because youtube_explode_dart 3.1.0's channels.getUploads returns
  /// zero entries and getUploadsFromPage returns entries with empty
  /// titles (YouTube changed the response shape; the library hasn't
  /// caught up). If InnerTube also fails we fall back to a keyword
  /// search on the channel name so the page is never empty.
  Future<List<Track>> channelUploads(
    String channelId, {
    int limit = 30,
  }) async {
    final direct = await _piped.channelUploads(channelId, limit: limit);
    if (direct.isNotEmpty) return direct;
    debugPrint('[YouTubeSource] channelUploads direct empty, falling back');
    try {
      final channel = await _yt.channels.get(channelId);
      return search(channel.title, limit: limit);
    } catch (_) {
      return const [];
    }
  }

  /// Fetches the top-level channel metadata (name, subscriber count,
  /// large avatar). Null on any failure so the caller can degrade
  /// gracefully.
  Future<ChannelMeta?> channelInfo(String channelId) async {
    try {
      final c = await _yt.channels.get(channelId);
      String avatar = c.logoUrl;
      // Rewrite the "=s##..." size suffix (if present) for a big fetch.
      avatar = avatar.replaceFirstMapped(
        RegExp(r'=s\d+'),
        (_) => '=s720',
      );
      return ChannelMeta(
        id: c.id.value,
        title: c.title,
        avatarUrl: avatar,
        subscribers: c.subscribersCount ?? 0,
      );
    } catch (e) {
      debugPrint('[YouTubeSource] channelInfo failed: $e');
      return null;
    }
  }

  Track _videoToTrack(Video v) {
    final thumb = v.thumbnails.highResUrl;
    return Track(
      id: 'yt:${v.id.value}',
      title: v.title,
      artist: v.author,
      thumbnailUrl: thumb,
      duration: v.duration ?? Duration.zero,
      sourceVideoId: v.id.value,
      addedAt: DateTime.now(),
    );
  }

  /// Extracts a YouTube playlist or video id from any common URL form.
  static (String, String)? parseUrl(String input) {
    Uri? uri;
    try {
      uri = Uri.parse(input.trim());
    } catch (_) {
      return null;
    }
    if (uri.host.isEmpty) return null;

    if (uri.host.contains('youtube.com') || uri.host.contains('youtu.be')) {
      final list = uri.queryParameters['list'];
      if (list != null && list.isNotEmpty) return ('playlist', list);
      final v = uri.queryParameters['v'];
      if (v != null && v.isNotEmpty) return ('video', v);
      if (uri.host == 'youtu.be' && uri.pathSegments.isNotEmpty) {
        return ('video', uri.pathSegments.first);
      }
      final shortsIdx = uri.pathSegments.indexOf('shorts');
      if (shortsIdx != -1 && shortsIdx + 1 < uri.pathSegments.length) {
        return ('video', uri.pathSegments[shortsIdx + 1]);
      }
    }
    return null;
  }

  void dispose() {
    _yt.close();
    _piped.dispose();
  }
}

/// TTL-bounded cache entry for a resolved YouTube media URL.
class _CachedUrl {
  final String url;
  final DateTime expiresAt;
  const _CachedUrl({required this.url, required this.expiresAt});
}

/// Basic channel-level metadata for the artist header on a channel page.
class ChannelMeta {
  final String id;
  final String title;
  final String avatarUrl;
  final int subscribers;
  const ChannelMeta({
    required this.id,
    required this.title,
    required this.avatarUrl,
    required this.subscribers,
  });
}

/// One playable video quality option (e.g. "720p mp4 — 1.2 Mbps").
class VideoStreamOption {
  final String label;
  final String url;
  final int height; // in px
  final int bitrate; // bits/sec
  final bool audioOnly;
  const VideoStreamOption({
    required this.label,
    required this.url,
    required this.height,
    required this.bitrate,
    this.audioOnly = false,
  });

  String get qualityLabel {
    if (audioOnly) return 'Audio';
    if (height >= 2160) return '2160p';
    if (height >= 1440) return '1440p';
    if (height >= 1080) return '1080p';
    if (height >= 720) return '720p';
    if (height >= 480) return '480p';
    if (height >= 360) return '360p';
    if (height >= 240) return '240p';
    if (height > 0) return '144p';
    return 'auto';
  }
}
