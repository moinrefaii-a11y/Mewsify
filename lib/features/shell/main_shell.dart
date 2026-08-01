import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../home/home_screen.dart';
import '../library/library_screen.dart';
import '../profile/profile_screen.dart';
import '../search/search_screen.dart';
import '../../core/providers.dart';
import '../../widgets/mini_player.dart';

import '../browser/browser_screen.dart';
import '../update/update_sheet.dart';

/// Top-level scaffold: tabs + persistent mini player above the
/// navigation bar. Tapping the mini player opens the full Now Playing
/// screen (handled inside MiniPlayer).
class MainShell extends ConsumerStatefulWidget {
  const MainShell({super.key});

  @override
  ConsumerState<MainShell> createState() => _MainShellState();
}

class _MainShellState extends ConsumerState<MainShell>
    with WidgetsBindingObserver {
  int _index = 0;
  // Which tab index is the Browse tab? Depends on the platform because
  // web builds don't include Browse.
  static const int _browseTabIndex = 2;

  // Track which tabs have been visited to defer building until first visit.
  final Set<int> _visited = {0};

  Timer? _updateCheckTimer;
  bool _updateDialogShown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Let the native/Flutter splash handoff finish before presenting a modal.
    // This also avoids spending the one update attempt during cold-start
    // network initialization.
    _updateCheckTimer = Timer(
      const Duration(milliseconds: 1200),
      () => unawaited(_checkForUpdate()),
    );
  }

  @override
  void dispose() {
    _updateCheckTimer?.cancel();
    _hoistGeneration++;
    _isForeground = false;
    ref.read(browserBackgroundHandoffProvider.notifier).state = false;
    ref.read(browserActiveProvider.notifier).state = false;
    final resumeRequest = ref.read(browserResumeRequestProvider);
    resumeRequest?.complete(false);
    ref.read(browserResumeRequestProvider.notifier).state = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Backgrounding while a YouTube watch page is loaded in the Browse
  /// tab kills the WebView's audio (that's a Chromium constraint we
  /// can't override). To make the "browser video keeps playing in
  /// background" behaviour work anyway, we hoist the currently visible
  /// video into MewSify's own native audio pipeline the moment the app
  /// goes inactive.
  /// Track the last videoId we hoisted so we don't re-fire on every
  /// tiny lifecycle transition (Android emits inactive→paused→inactive
  /// repeatedly on some devices).
  String? _lastHoistedId;
  double _hoistedFromSeconds = 0.0;
  int _hoistGeneration = 0;
  bool _isForeground = true;
  Future<void>? _hoistTask;

  /// Track the videoId we've pre-warmed on the native audio pipeline
  /// so we don't re-warm on every browser URL change or rebuild.
  String? _warmedForVideoId;
  String? _warmingForVideoId;
  int _warmRequest = 0;
  Future<void>? _warmTask;

  /// Keeps the original in-flight warm future for a video. Repeated WebView
  /// URL notifications for the same watch page must not replace it with an
  /// already-completed no-op future while a background handoff is waiting.
  void _scheduleWarmForBrowse(String? urlStr) {
    if (urlStr == null || urlStr.isEmpty) return;
    final uri = Uri.tryParse(urlStr);
    if (uri == null) return;
    final id = _extractVideoId(uri);
    if (id == null) return;
    if (_warmingForVideoId == id && _warmTask != null) return;
    _warmTask = _maybeWarmForBrowse(urlStr);
  }

  /// Resolve the track and native audio URL while the Browse page is still in
  /// the foreground. Source/player state is committed only if a later
  /// background handoff resumes this warm successfully.
  Future<void> _maybeWarmForBrowse(String? urlStr) async {
    if (urlStr == null || urlStr.isEmpty) return;
    Uri uri;
    try {
      uri = Uri.parse(urlStr);
    } catch (_) {
      return;
    }
    final id = _extractVideoId(uri);
    if (id == null) return;
    if (_warmedForVideoId == id && _warmingForVideoId == null) return;
    if (_warmingForVideoId == id) return;

    final request = ++_warmRequest;
    _warmingForVideoId = id;
    try {
      final yt = ref.read(youtubeSourceProvider);
      final track = await yt.getTrack(id);
      if (request != _warmRequest) return;
      final warmed =
          await ref.read(audioHandlerProvider).prepareForBackgroundHoist(track);
      if (request == _warmRequest && warmed) _warmedForVideoId = id;
    } catch (e) {
      debugPrint('[Shell] warm failed: $e');
      if (request == _warmRequest && _warmedForVideoId == id) {
        _warmedForVideoId = null;
      }
    } finally {
      if (request == _warmRequest) _warmingForVideoId = null;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (kIsWeb) return;
    if (state == AppLifecycleState.resumed) {
      _isForeground = true;
      ref.read(browserBackgroundHandoffProvider.notifier).state = false;
      ref.read(browserActiveProvider.notifier).state =
          _index == _browseTabIndex;
      final generation = _hoistGeneration;
      unawaited(_maybeReturnToBrowse(generation));
      return;
    }
    if (state != AppLifecycleState.inactive &&
        state != AppLifecycleState.paused) {
      return;
    }
    _isForeground = false;
    if (_index != _browseTabIndex) {
      ref.read(browserBackgroundHandoffProvider.notifier).state = false;
      ref.read(browserActiveProvider.notifier).state = false;
      return;
    }
    final urlStr = ref.read(browserCurrentUrlProvider);
    if (urlStr == null || urlStr.isEmpty) return;
    Uri uri;
    try {
      uri = Uri.parse(urlStr);
    } catch (_) {
      return;
    }
    final id = _extractVideoId(uri);
    if (id == null) return;
    if (_lastHoistedId == id) return;
    final generation = ++_hoistGeneration;
    _lastHoistedId = id;
    _hoistedFromSeconds = ref.read(browserVideoPositionProvider);
    ref.read(browserBackgroundHandoffProvider.notifier).state = true;
    _hoistTask = _resumeHoist(id, _hoistedFromSeconds, generation);
  }

  /// Fast path executed on app-going-background: assume the pipeline is
  /// pre-warmed (see [_maybeWarmForBrowse]) and just flip to playing
  /// at the correct position. Falls back to a full [playWithAutoplay]
  /// only if the warm didn't happen (edge cases: user opens app for
  /// the first time then immediately backgrounds).
  Future<void> _resumeHoist(
    String videoId,
    double fromSeconds,
    int generation,
  ) async {
    final handler = ref.read(audioHandlerProvider);
    final startAt = Duration(milliseconds: (fromSeconds * 1000).round());
    var started = false;
    try {
      if (_warmingForVideoId == videoId && _warmTask != null) {
        await _warmTask!.timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        if (generation != _hoistGeneration || _isForeground) return;
      }

      if (_warmedForVideoId == videoId) {
        started = await handler.resumeWarmedHoist(
          videoId: videoId,
          startAt: startAt,
        );
        if (generation != _hoistGeneration) return;
        if (started) {
          final track = handler.currentTrack;
          if (track != null && track.sourceVideoId == videoId) {
            await ref.read(libraryProvider).recordPlay(track);
          }
        }
      }

      if (!started) {
        // Slow path: warming was unavailable, failed, or was superseded.
        final yt = ref.read(youtubeSourceProvider);
        final track = await yt.getTrack(videoId);
        if (generation != _hoistGeneration || _isForeground) return;
        await handler.playWithAutoplay(track);
        if (generation != _hoistGeneration) return;
        if (startAt > Duration.zero) await handler.seek(startAt);
        started = await _waitForNativePlayback(videoId);
        if (generation != _hoistGeneration) return;
        if (started) await ref.read(libraryProvider).recordPlay(track);
      }

      if (started && generation == _hoistGeneration && !_isForeground) {
        // Native playback is now audible. Only at this point pause the WebView
        // and end the handoff gate, eliminating the previous silence window.
        ref.read(browserActiveProvider.notifier).state = false;
        ref.read(browserBackgroundHandoffProvider.notifier).state = false;
      }

      if (started &&
          generation == _hoistGeneration &&
          !_isForeground &&
          mounted) {
        final title = handler.currentTrack?.title ?? 'this video';
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('Playing "$title" in background'),
              duration: const Duration(seconds: 3),
              behavior: SnackBarBehavior.floating,
            ),
          );
      }
    } catch (e) {
      debugPrint('[Hoist] resume failed: $e');
    } finally {
      if (!started &&
          generation == _hoistGeneration &&
          _lastHoistedId == videoId) {
        // A cancelled/failed transfer must be retryable on the next lifecycle
        // event. Keep the WebView unpaused because native audio never became
        // the audible owner.
        _lastHoistedId = null;
        _hoistTask = null;
        ref.read(browserBackgroundHandoffProvider.notifier).state = false;
      }
    }
  }

  Future<bool> _waitForNativePlayback(String videoId) async {
    final handler = ref.read(audioHandlerProvider);
    bool isExpectedTrackPlaying() =>
        handler.rawPlayer.playing &&
        handler.currentTrack?.sourceVideoId == videoId;

    if (isExpectedTrackPlaying()) return true;
    try {
      await handler.playingStream
          .firstWhere((playing) => playing)
          .timeout(const Duration(seconds: 5));
    } on TimeoutException {
      return false;
    }
    return isExpectedTrackPlaying();
  }

  /// Called on resume. If we hoisted a WebView video into native audio
  /// while the app was away and the user came back to the Browse tab,
  /// hand playback back to the WebView so their visual experience is
  /// uninterrupted. We seek the WebView video to native audio's
  /// current second, tell it to play, then pause native audio.
  Future<void> _maybeReturnToBrowse(int generation) async {
    final hoistedId = _lastHoistedId;
    if (hoistedId == null) return;

    // A foreground transition can arrive while the native handoff is still
    // resolving. Wait for that exact handoff before deciding whether audio
    // needs to be returned, otherwise it can commit after an early no-op.
    final pendingHoist = _hoistTask;
    if (pendingHoist != null) await pendingHoist;
    if (!mounted ||
        !_isForeground ||
        generation != _hoistGeneration ||
        _lastHoistedId != hoistedId ||
        _index != _browseTabIndex) {
      return;
    }

    final handler = ref.read(audioHandlerProvider);
    final current = handler.currentTrack;
    if (current == null || current.sourceVideoId != hoistedId) {
      _lastHoistedId = null;
      _hoistTask = null;
      return;
    }

    // Ask the WebView to seek and play, and require an acknowledgement that
    // playback really started. If Chromium is suspended or rejects play(),
    // native audio remains alive instead of leaving both players stopped.
    final resumeSec = handler.rawPlayer.position.inMilliseconds / 1000.0;
    final browserPlaying = await _seekBrowserVideoAndPlay(
      videoId: hoistedId,
      seconds: resumeSec,
    );
    if (!browserPlaying ||
        !mounted ||
        !_isForeground ||
        generation != _hoistGeneration ||
        _index != _browseTabIndex) {
      return;
    }

    try {
      await handler.pause();
    } catch (_) {
      return;
    }
    _lastHoistedId = null; // allow another hoist next background
    _hoistTask = null;
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('Resumed video in Browse'),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
    }
  }

  Future<bool> _seekBrowserVideoAndPlay({
    required String videoId,
    required double seconds,
  }) async {
    final previous = ref.read(browserResumeRequestProvider);
    previous?.complete(false);
    final request = BrowserResumeRequest(videoId: videoId, seconds: seconds);
    ref.read(browserResumeRequestProvider.notifier).state = request;
    try {
      return await request.completed.timeout(
        const Duration(seconds: 3),
        onTimeout: () => false,
      );
    } finally {
      if (identical(ref.read(browserResumeRequestProvider), request)) {
        ref.read(browserResumeRequestProvider.notifier).state = null;
      }
    }
  }

  String? _extractVideoId(Uri uri) {
    if (uri.host.contains('youtube.com')) {
      final v = uri.queryParameters['v'];
      if (v != null && v.isNotEmpty) return v;
      final segs = uri.pathSegments;
      final shortsIdx = segs.indexOf('shorts');
      if (shortsIdx != -1 && shortsIdx + 1 < segs.length) {
        return segs[shortsIdx + 1];
      }
    } else if (uri.host == 'youtu.be' && uri.pathSegments.isNotEmpty) {
      return uri.pathSegments.first;
    }
    return null;
  }

  Future<void> _checkForUpdate() async {
    if (_updateDialogShown || !mounted) return;
    const retryDelays = <Duration>[
      Duration.zero,
      Duration(seconds: 2),
      Duration(seconds: 5),
    ];

    for (var attempt = 0; attempt < retryDelays.length; attempt++) {
      final delay = retryDelays[attempt];
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      if (!mounted || _updateDialogShown) return;
      if (attempt > 0) ref.invalidate(updateCheckProvider);

      try {
        final info = await ref.read(updateCheckProvider.future);
        if (!mounted || info == null || UpdateSheet.isDismissed(info)) return;
        _updateDialogShown = true;
        await UpdateSheet.show(context, info);
        return;
      } catch (error) {
        debugPrint('[Update] startup check ${attempt + 1} failed: $error');
        // Retry only thrown network/API/parse failures. A successful null
        // result means this installation is already current and returned above.
      }
    }
  }

  static final List<Widget Function()> _pageBuilders = kIsWeb
      ? [
          () => const HomeScreen(),
          () => const SearchScreen(),
          () => const LibraryScreen(),
          () => const ProfileScreen(),
        ]
      : [
          () => const HomeScreen(),
          () => const SearchScreen(),
          () => const BrowserScreen(),
          () => const LibraryScreen(),
          () => const ProfileScreen(),
        ];

  static const List<NavigationDestination> _destinations = kIsWeb
      ? [
          NavigationDestination(
              icon: Icon(Icons.home_outlined),
              selectedIcon: Icon(Icons.home),
              label: 'Home'),
          NavigationDestination(
              icon: Icon(Icons.search_outlined),
              selectedIcon: Icon(Icons.search),
              label: 'Search'),
          NavigationDestination(
              icon: Icon(Icons.library_music_outlined),
              selectedIcon: Icon(Icons.library_music),
              label: 'Library'),
          NavigationDestination(
              icon: Icon(Icons.person_outline),
              selectedIcon: Icon(Icons.person),
              label: 'You'),
        ]
      : [
          NavigationDestination(
              icon: Icon(Icons.home_outlined),
              selectedIcon: Icon(Icons.home),
              label: 'Home'),
          NavigationDestination(
              icon: Icon(Icons.search_outlined),
              selectedIcon: Icon(Icons.search),
              label: 'Search'),
          NavigationDestination(
              icon: Icon(Icons.public_outlined),
              selectedIcon: Icon(Icons.public),
              label: 'Browse'),
          NavigationDestination(
              icon: Icon(Icons.library_music_outlined),
              selectedIcon: Icon(Icons.library_music),
              label: 'Library'),
          NavigationDestination(
              icon: Icon(Icons.person_outline),
              selectedIcon: Icon(Icons.person),
              label: 'You'),
        ];

  @override
  Widget build(BuildContext context) {
    // Surface playback errors as snackbars.
    ref.listen(playerErrorProvider, (_, next) {
      final msg = next.valueOrNull;
      if (msg == null) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
        );
    });

    // Pre-warm the native audio pipeline whenever the Browser tab
    // lands on a new /watch page. This means backgrounding the app
    // triggers a synchronous `play()` instead of a slow async
    // resolve → set-source → play chain that Android 14+ can block
    // from a paused-app state.
    ref.listen<String?>(browserCurrentUrlProvider, (_, next) {
      _scheduleWarmForBrowse(next);
    });

    // Hide the mini player on the Browse tab so it doesn't sit on top
    // of the YouTube UI (the browser tab has its own top-bar controls).
    final showMiniPlayer = kIsWeb || _index != _browseTabIndex;

    return Scaffold(
      body: IndexedStack(
        index: _index,
        children: List.generate(_pageBuilders.length, (i) {
          if (_visited.contains(i)) return _pageBuilders[i]();
          return const SizedBox.shrink();
        }),
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showMiniPlayer) const MiniPlayer(),
          NavigationBar(
            animationDuration: const Duration(milliseconds: 240),
            selectedIndex: _index,
            onDestinationSelected: (i) {
              _visited.add(i);
              ref.read(browserBackgroundHandoffProvider.notifier).state = false;
              ref.read(browserActiveProvider.notifier).state =
                  !kIsWeb && _isForeground && i == _browseTabIndex;
              setState(() => _index = i);
            },
            destinations: _destinations,
          ),
        ],
      ),
    );
  }
}
