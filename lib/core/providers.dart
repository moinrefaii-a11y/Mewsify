import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../data/models/track.dart';
import '../data/repositories/library_repository.dart';
import '../data/sources/youtube_source.dart';
import '../main.dart'
    show
        audioHandler,
        dataManagementService,
        diagnosticService,
        listeningStatsService,
        youtubeSource;
import '../services/playback_controller.dart';
import '../services/data_management_service.dart';
import '../services/diagnostic_service.dart';
import '../services/listening_stats_service.dart';
import '../services/overlay_service.dart';
import '../services/playlist_transfer_service.dart';
import '../services/update_service.dart';

/// Singleton-style providers that hand out the long-lived services.
/// Process-wide YouTube resolver shared with the audio service and deep links.
/// It owns manifest/URL caches for the whole app, so the provider must not
/// dispose it when an individual widget/provider scope goes away.
final youtubeSourceProvider = Provider<YouTubeSource>((ref) => youtubeSource);

final libraryProvider =
    Provider<LibraryRepository>((ref) => LibraryRepository());

final audioHandlerProvider =
    Provider<PlaybackController>((ref) => audioHandler);

final listeningStatsServiceProvider =
    Provider<ListeningStatsService>((ref) => listeningStatsService);

final diagnosticServiceProvider =
    Provider<DiagnosticService>((ref) => diagnosticService);

final dataManagementServiceProvider =
    Provider<DataManagementService>((ref) => dataManagementService);

final playlistTransferServiceProvider = Provider<PlaylistTransferService>(
  (ref) => const PlaylistTransferService(),
);

final overlayServiceProvider = Provider<OverlayService>(
  (ref) => OverlayService(ref.watch(audioHandlerProvider)),
);

// --- UI state ----------------------------------------------------------

/// Currently displayed search results.
final searchResultsProvider = StateProvider<List<Track>>((ref) => []);

/// Whether a search request is in flight.
final searchLoadingProvider = StateProvider<bool>((ref) => false);

/// Trending tracks shown on the home tab. Filtered to real songs
/// (2–8 min) and de-mixed so we don't surface 40-minute "mix" /
/// compilation uploads as "trending now".
final trendingProvider = FutureProvider<List<Track>>((ref) async {
  final yt = ref.watch(youtubeSourceProvider);
  final raw = await yt.trending(limit: 50);
  final filtered =
      raw.where((t) => _looksLikeASong(t, requireKnownDuration: true)).toList();
  return filtered.isEmpty ? raw.take(25).toList() : filtered.take(25).toList();
});

/// Public alias so feature screens (e.g. the genre sheet) can reuse
/// the same song-length filter.
bool looksLikeASong(Track t, {bool requireKnownDuration = false}) =>
    _looksLikeASong(t, requireKnownDuration: requireKnownDuration);

/// Heuristic: keep normal-length songs, drop hour-long mixes and
/// compilation/playlist uploads. For trending we also drop unknown
/// (0) durations — those are usually live streams / premieres, not
/// songs.
bool _looksLikeASong(Track t, {bool requireKnownDuration = true}) {
  final s = t.duration.inSeconds;
  if (s == 0) return !requireKnownDuration;
  if (s < 60 || s > 8 * 60) return false;
  return !_titleLooksLong(t.title);
}

bool _titleLooksLong(String title) {
  final l = title.toLowerCase();
  const blockers = [
    'mix',
    'compilation',
    'full album',
    'nonstop',
    'non stop',
    'jukebox',
    'hour',
    'hours',
    'megamix',
    'mashup',
    'top 100',
    'top 50',
    'playlist',
    'all songs',
    'back to back',
    'full movie',
    'live stream',
    'lofi radio',
    '24/7',
  ];
  for (final b in blockers) {
    if (l.contains(b)) return true;
  }
  return false;
}

/// Representative image for a curated artist name (their round avatar
/// in the "Top artists" row). Uses the first search result's artwork.
final artistImageProvider =
    FutureProvider.family<String?, String>((ref, name) async {
  final yt = ref.watch(youtubeSourceProvider);
  try {
    final results = await yt.search('$name songs', limit: 1);
    return results.isNotEmpty ? results.first.thumbnailUrl : null;
  } catch (_) {
    return null;
  }
});

/// Personalized "Made for you" feed — pulls related videos from the
/// user's most recently played track, mirroring Spotify's "Daily Mix"
/// idea on a much simpler signal.
final madeForYouProvider = FutureProvider<List<Track>>((ref) async {
  final library = ref.watch(libraryProvider);
  final history = library.history;
  if (history.isEmpty) return const [];
  final yt = ref.watch(youtubeSourceProvider);
  return yt.related(history.first.sourceVideoId, limit: 20);
});

/// Family of category-specific feeds. Each row on the home screen
/// (Bollywood, Hindi, Telugu, Podcasts, etc.) is a different instance
/// of this provider keyed by the search query.
final categoryFeedProvider =
    FutureProvider.family<List<Track>, String>((ref, query) async {
  final yt = ref.watch(youtubeSourceProvider);
  final raw = await yt.search(query, limit: 30);
  // Drop hour-long mixes / compilations / live radio so category rows
  // show actual songs. Keep unknown-duration items (music-search
  // results often omit duration) but still apply the title blocklist.
  final filtered = raw
      .where((t) => _looksLikeASong(t, requireKnownDuration: false))
      .toList();
  return (filtered.isEmpty ? raw : filtered).take(18).toList();
});

/// Live progress for the player UI.
final progressProvider = StreamProvider<ProgressData>((ref) {
  return ref.watch(audioHandlerProvider).progressStream;
});

/// Whether audio is actually playing right now. Used to gate the
/// animated "now playing" bars so they freeze when paused/stopped
/// instead of animating forever.
final isPlayingProvider = StreamProvider<bool>((ref) {
  return ref.watch(audioHandlerProvider).playingStream;
});

/// Bumped on pull-to-refresh so the "Recently played" row can re-take
/// its snapshot on demand (it deliberately does NOT live-update, to
/// avoid reshuffling under the user's finger when they tap a card).
final recentsNonceProvider = StateProvider<int>((_) => 0);

// --- Theme settings ---------------------------------------------------

/// User-selected ThemeMode (system / light / dark). Persisted in Hive.
final themeModeProvider = StateNotifierProvider<ThemeModeNotifier, ThemeMode>(
  (ref) => ThemeModeNotifier(),
);

/// User-selected accent color seed. Persisted in Hive.
final themeSeedProvider = StateNotifierProvider<ThemeSeedNotifier, int>(
  (ref) => ThemeSeedNotifier(),
);

class ThemeModeNotifier extends StateNotifier<ThemeMode> {
  ThemeModeNotifier() : super(_load());

  static ThemeMode _load() {
    final box = Hive.box('settings');
    final raw = box.get('themeMode', defaultValue: 'dark') as String;
    return ThemeMode.values.firstWhere(
      (m) => m.name == raw,
      orElse: () => ThemeMode.dark,
    );
  }

  Future<void> set(ThemeMode mode) async {
    state = mode;
    await Hive.box('settings').put('themeMode', mode.name);
  }
}

class ThemeSeedNotifier extends StateNotifier<int> {
  ThemeSeedNotifier()
      : super(
          Hive.box('settings').get('themeSeed', defaultValue: 0xFF1DB954)
              as int,
        );

  Future<void> set(int colorValue) async {
    state = colorValue;
    await Hive.box('settings').put('themeSeed', colorValue);
  }
}

/// Preferred video quality. `0` means Auto; fixed choices are 360/480/720.
/// Auto starts at 480p and may move to 720p when the buffered video remains
/// healthy. Persisted so reopening Now Playing keeps the user's preference.
final videoQualityProvider = StateNotifierProvider<VideoQualityNotifier, int>(
  (ref) => VideoQualityNotifier(),
);

class VideoQualityNotifier extends StateNotifier<int> {
  VideoQualityNotifier() : super(_load());

  static int _load() {
    final value = Hive.box('settings')
        .get('videoPreferredHeight', defaultValue: 0) as int;
    return const {0, 360, 480, 720}.contains(value) ? value : 0;
  }

  Future<void> set(int height) async {
    if (!const {0, 360, 480, 720}.contains(height)) return;
    state = height;
    await Hive.box('settings').put('videoPreferredHeight', height);
  }
}

/// PRO: whether the Now Playing screen uses the animated "flowing
/// gradient" background (soft album-art color blobs drifting across each
/// other) instead of the static blurred backdrop. Persisted in Hive;
/// defaults OFF — it's an opt-in premium effect, so the static backdrop
/// (cheaper) stays the default for everyone.
final flowingGradientProvider =
    StateNotifierProvider<FlowingGradientNotifier, bool>(
  (ref) => FlowingGradientNotifier(),
);

class FlowingGradientNotifier extends StateNotifier<bool> {
  FlowingGradientNotifier()
      : super(Hive.box('settings').get('flowingGradient', defaultValue: false)
            as bool);

  Future<void> set(bool enabled) async {
    state = enabled;
    await Hive.box('settings').put('flowingGradient', enabled);
  }
}

/// Stream of player errors (network 403, source not found, etc.).
final playerErrorProvider = StreamProvider<String?>((ref) {
  return ref.watch(audioHandlerProvider).errorEvents.stream;
});

/// Whether the Now Playing screen renders the actual YouTube video
/// (true) or just the album art (false). Defaults to "photo" mode.
final videoModeProvider = StateProvider<bool>((ref) => false);

/// True when the YouTube embed in video mode is currently playing.
/// (We dropped video_player in favor of a YouTube embed for true HD
/// playback. The embed is a black box — we just track on/off here.)
final videoPlayingProvider = StateProvider<bool>((ref) => false);

/// Result of the GitHub-based update check. Emits null only when this build is
/// current; request/API failures surface so MainShell can retry after startup.
final updateCheckProvider = FutureProvider<UpdateInfo?>((ref) async {
  return UpdateService().check();
});

/// Reactive shuffle mode for the player UI.
final shuffleModeProvider = StreamProvider<bool>((ref) {
  return ref.watch(audioHandlerProvider).shuffleMode.stream;
});

/// Reactive repeat mode (off/all/one) for the player UI.
final repeatModeProvider = StreamProvider<PlaybackRepeat>((ref) {
  return ref.watch(audioHandlerProvider).repeatMode.stream;
});

/// Active sleep timer remaining duration. Null when disabled.
final sleepTimerProvider = StreamProvider<Duration?>((ref) {
  return ref.watch(audioHandlerProvider).sleepTimer.stream;
});

/// Whether Browse is the visible foreground tab. BrowserScreen uses this to
/// suspend its JavaScript timers and video when hidden so stale WebView events
/// cannot pause native music or consume frame time.
final browserActiveProvider = StateProvider<bool>((_) => false);

/// True only while a visible Browse video is being transferred to native
/// background audio. BrowserScreen stops callbacks/timers and acknowledges
/// that the exact WebView video is paused before app audio may start.
final browserBackgroundHandoffProvider = StateProvider<bool>((_) => false);

/// Current URL the Browse tab's WebView is on. Used by the shell to
/// hoist an in-browser YouTube video into the native audio queue when
/// the app is backgrounded (so playback continues instead of stopping
/// as soon as the WebView loses its surface).
final browserCurrentUrlProvider = StateProvider<String?>((_) => null);

/// Live position (seconds) of an actively playing video element inside the
/// Browse tab. The callback is activation- and video-identity-gated.
final browserVideoPositionProvider = StateProvider<double>((_) => 0.0);

/// One acknowledged WebView-to-native transfer. Native playback starts only
/// after BrowserScreen confirms that the expected video element is paused, so
/// the WebView and app backend never own audible playback concurrently.
final class BrowserPauseRequest {
  BrowserPauseRequest({required this.videoId});

  final String videoId;
  final Completer<bool> _completion = Completer<bool>();

  Future<bool> get completed => _completion.future;

  void complete(bool success) {
    if (!_completion.isCompleted) _completion.complete(success);
  }
}

final browserPauseRequestProvider =
    StateProvider<BrowserPauseRequest?>((_) => null);

/// One acknowledged native-audio-to-WebView handback. Native playback is
/// paused before BrowserScreen is asked to start the expected video, ensuring
/// there is never a period with two audible playback owners.
final class BrowserResumeRequest {
  BrowserResumeRequest({
    required this.videoId,
    required this.seconds,
  });

  final String videoId;
  final double seconds;
  final Completer<bool> _completion = Completer<bool>();

  Future<bool> get completed => _completion.future;

  void complete(bool success) {
    if (!_completion.isCompleted) _completion.complete(success);
  }
}

final browserResumeRequestProvider =
    StateProvider<BrowserResumeRequest?>((_) => null);

/// Reactive view of the full playback queue. Backed by the audio
/// handler's `queue` subject, which is re-broadcast on every mutation
/// (set, reorder, remove, shuffle, autoplay-append) — so widgets like
/// the "Up next" peek update the instant the queue changes instead of
/// waiting for an unrelated rebuild.
final queueProvider = StreamProvider<List<Track>>((ref) {
  final handler = ref.watch(audioHandlerProvider);
  return handler.queue.map(
    (items) => items.map(handler.trackFromMediaItem).toList(),
  );
});

/// The currently playing track (or null when nothing is playing).
final currentTrackProvider = StreamProvider<Track?>((ref) {
  final handler = ref.watch(audioHandlerProvider);
  return handler.mediaItem.map((item) {
    if (item == null) return null;
    return Track(
      id: item.id,
      title: item.title,
      artist: item.artist ?? 'Unknown',
      album: item.album,
      thumbnailUrl: item.artUri?.toString() ?? '',
      duration: item.duration ?? Duration.zero,
      sourceVideoId: item.extras?['videoId'] as String? ?? '',
      addedAt: DateTime.now(),
    );
  });
});
