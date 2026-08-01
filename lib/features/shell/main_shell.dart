import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../home/home_screen.dart';
import '../library/library_screen.dart';
import '../profile/profile_screen.dart';
import '../search/search_screen.dart';
import '../../core/providers.dart';
import '../../services/playback_controller.dart';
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
  ScaffoldMessengerState? _scaffoldMessenger;
  bool _contextActive = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _contextActive = true;
    _scaffoldMessenger = ScaffoldMessenger.maybeOf(context);
  }

  @override
  void activate() {
    super.activate();
    _contextActive = true;
  }

  @override
  void deactivate() {
    _contextActive = false;
    super.deactivate();
  }

  void _showShellSnackBar(SnackBar snackBar) {
    final messenger = _scaffoldMessenger;
    if (!_contextActive || messenger == null || !messenger.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(snackBar);
  }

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
    _contextActive = false;
    _scaffoldMessenger = null;
    _updateCheckTimer?.cancel();
    _hoistGeneration++;
    _isForeground = false;
    ref.read(browserBackgroundHandoffProvider.notifier).state = false;
    ref.read(browserActiveProvider.notifier).state = false;
    final pauseRequest = ref.read(browserPauseRequestProvider);
    pauseRequest?.complete(false);
    ref.read(browserPauseRequestProvider.notifier).state = null;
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
    final yt = ref.read(youtubeSourceProvider);
    final handler = ref.read(audioHandlerProvider);
    try {
      final track = await yt.getTrack(id);
      if (!mounted || request != _warmRequest) return;
      final warmed = await handler.prepareForBackgroundHoist(track);
      if (mounted && request == _warmRequest && warmed) {
        _warmedForVideoId = id;
      }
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
    final previousPauseRequest = ref.read(browserPauseRequestProvider);
    previousPauseRequest?.complete(false);
    final pauseRequest = BrowserPauseRequest(videoId: id);
    ref.read(browserPauseRequestProvider.notifier).state = pauseRequest;
    ref.read(browserActiveProvider.notifier).state = false;
    ref.read(browserBackgroundHandoffProvider.notifier).state = true;
    _hoistTask =
        _resumeHoist(id, _hoistedFromSeconds, generation, pauseRequest);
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
    BrowserPauseRequest pauseRequest,
  ) async {
    final handler = ref.read(audioHandlerProvider);
    final yt = ref.read(youtubeSourceProvider);
    final library = ref.read(libraryProvider);
    final pauseRequestNotifier = ref.read(browserPauseRequestProvider.notifier);
    final handoffNotifier = ref.read(browserBackgroundHandoffProvider.notifier);
    final startAt = Duration(milliseconds: (fromSeconds * 1000).round());
    var started = false;
    try {
      // Never start app audio until the WebView acknowledges that its exact
      // video is paused. This trades a short handoff gap for deterministic,
      // single-owner AVAudioSession behavior.
      final browserPaused = await pauseRequest.completed.timeout(
        const Duration(seconds: 2),
        onTimeout: () => false,
      );
      if (!browserPaused ||
          !mounted ||
          generation != _hoistGeneration ||
          _isForeground) {
        return;
      }

      if (_warmingForVideoId == videoId && _warmTask != null) {
        await _warmTask!.timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        if (!mounted || generation != _hoistGeneration || _isForeground) {
          return;
        }
      }

      if (_warmedForVideoId == videoId) {
        started = await handler.resumeWarmedHoist(
          videoId: videoId,
          startAt: startAt,
        );
        if (!mounted || generation != _hoistGeneration) return;
        if (started) {
          final track = handler.currentTrack;
          if (track != null && track.sourceVideoId == videoId) {
            await library.recordPlay(track);
          }
        }
      }

      if (!started) {
        // Slow path: warming was unavailable, failed, or was superseded.
        final track = await yt.getTrack(videoId);
        if (!mounted || generation != _hoistGeneration || _isForeground) {
          return;
        }
        await handler.playWithAutoplay(track);
        if (!mounted || generation != _hoistGeneration) return;
        if (startAt > Duration.zero) await handler.seek(startAt);
        started = await _waitForNativePlayback(videoId, handler);
        if (!mounted || generation != _hoistGeneration) return;
        if (started) await library.recordPlay(track);
      }

      if (started && generation == _hoistGeneration && !_isForeground) {
        // Native playback starts only after the acknowledged WebView pause.
        // End the handoff gate once the app backend is confirmed audible.
        handoffNotifier.state = false;
      }

      if (started && generation == _hoistGeneration && !_isForeground) {
        final title = handler.currentTrack?.title ?? 'this video';
        _showShellSnackBar(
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
      if (identical(pauseRequestNotifier.state, pauseRequest)) {
        pauseRequestNotifier.state = null;
      }
      if (!started &&
          generation == _hoistGeneration &&
          _lastHoistedId == videoId) {
        // A cancelled/failed transfer must be retryable on the next lifecycle
        // event. Keep the WebView unpaused because native audio never became
        // the audible owner.
        _lastHoistedId = null;
        _hoistTask = null;
        handoffNotifier.state = false;
      }
    }
  }

  Future<bool> _waitForNativePlayback(
    String videoId,
    PlaybackController handler,
  ) async {
    bool isExpectedTrackPlaying() =>
        handler.playing && handler.currentTrack?.sourceVideoId == videoId;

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

    // Pause native audio before asking WebKit to resume. If WebKit rejects the
    // request, restore native playback so there is at most a brief silence and
    // never two audible owners.
    final resumeSec = handler.position.inMilliseconds / 1000.0;
    final wasPlaying = handler.playing;
    try {
      await handler.pause();
    } catch (_) {
      return;
    }

    final browserPlaying = await _seekBrowserVideoAndPlay(
      videoId: hoistedId,
      seconds: resumeSec,
    );
    final transferStillCurrent = mounted &&
        _isForeground &&
        generation == _hoistGeneration &&
        _index == _browseTabIndex;
    if (!browserPlaying || !transferStillCurrent) {
      if (wasPlaying && handler.currentTrack?.sourceVideoId == hoistedId) {
        try {
          await handler.play();
        } catch (_) {}
      }
      return;
    }

    _lastHoistedId = null; // allow another hoist next background
    _hoistTask = null;
    _showShellSnackBar(
      const SnackBar(
        content: Text('Resumed video in Browse'),
        duration: Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<bool> _seekBrowserVideoAndPlay({
    required String videoId,
    required double seconds,
  }) async {
    final notifier = ref.read(browserResumeRequestProvider.notifier);
    final previous = notifier.state;
    previous?.complete(false);
    final request = BrowserResumeRequest(videoId: videoId, seconds: seconds);
    notifier.state = request;
    try {
      return await request.completed.timeout(
        const Duration(seconds: 3),
        onTimeout: () => false,
      );
    } finally {
      if (identical(notifier.state, request)) notifier.state = null;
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
    // Surface playback errors as snackbars. Cache the messenger while this
    // element is active; resolving an inherited widget from a deactivated
    // context throws during route/application teardown.
    ref.listen(playerErrorProvider, (_, next) {
      final msg = next.valueOrNull;
      if (msg == null) return;
      _showShellSnackBar(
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
