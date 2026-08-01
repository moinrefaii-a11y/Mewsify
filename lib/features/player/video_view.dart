import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/providers.dart';
import '../../services/playback_controller.dart';

/// Native, ad-free video mode — the Demus / YMusic approach.
///
/// We resolve YouTube's **video-only** adaptive stream (no ads baked
/// into the media itself) and play it muted in a `video_player`
/// widget. The audio keeps coming from just_audio, which stays the
/// source of truth for position, pause/play, and track transitions.
/// A correction loop (see [_VideoViewState._startSyncLoop]) pulls the
/// video back into lockstep whenever it drifts.
///
/// Adds:
///   • A fullscreen button that opens the video in landscape
///     (immersive, system UI hidden).
///   • Buffering state handling so the sync loop stops fighting the
///     player while it's fetching more of the stream.
class VideoView extends ConsumerStatefulWidget {
  final String videoId;

  /// Kept for API compatibility with the caller in player_screen; we
  /// ignore it now because the audio is the position source of truth.
  final Duration startAt;
  final ValueChanged<Duration>? onPositionChange;

  const VideoView({
    super.key,
    required this.videoId,
    this.startAt = Duration.zero,
    this.onPositionChange,
  });

  /// Kept for API compatibility with the toggle handler. Audio is
  /// the master timeline now, so there's no separate video position
  /// to capture — return null.
  static Future<Duration?> captureCurrentPosition() async => null;

  @override
  ConsumerState<VideoView> createState() => _VideoViewState();
}

class _VideoViewState extends ConsumerState<VideoView> {
  VideoPlayerController? _controller;
  bool _initializing = true;
  String? _error;

  Timer? _syncTimer;
  Timer? _hideTimer;
  Future<void>? _syncInFlight;
  bool _switchingRes = false;
  bool _showControls = false;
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

  void _showVideoSnackBar(SnackBar snackBar) {
    final messenger = _scaffoldMessenger;
    if (!_contextActive || messenger == null || !messenger.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(snackBar);
  }

  /// The state owns every video controller. Fullscreen only borrows one while
  /// its tracked route is open; disposal first closes that route and waits for
  /// it to release the controller.
  PageRoute<void>? _fullscreenRoute;
  NavigatorState? _fullscreenNavigator;
  VideoPlayerController? _fullscreenController;
  Future<void>? _fullscreenClosed;

  /// Every load captures this generation. Track/quality changes invalidate
  /// older work so a slow previous request can never replace the latest one.
  int _loadGeneration = 0;
  int _qualityChangeGeneration = 0;

  /// 0 = Auto; fixed values are persisted by [videoQualityProvider].
  late int _qualityPreference;
  late int _preferredHeight;
  int _stableTicks = 0;
  int _bufferingTicks = 0;
  DateTime _lastAutoSwitch = DateTime.fromMillisecondsSinceEpoch(0);

  static const List<int> _resOptions = [0, 360, 480, 720];

  @override
  void initState() {
    super.initState();
    _qualityPreference = ref.read(videoQualityProvider);
    _preferredHeight = _qualityPreference == 0 ? 480 : _qualityPreference;
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant VideoView old) {
    super.didUpdateWidget(old);
    if (old.videoId != widget.videoId) {
      setState(() {
        _initializing = true;
        _error = null;
      });
      unawaited(_load(preserveCurrent: false));
    }
  }

  bool _isCurrentLoad(int generation, String videoId) {
    return mounted &&
        generation == _loadGeneration &&
        videoId == widget.videoId;
  }

  bool _isCurrentController(
    VideoPlayerController controller,
    int generation,
  ) {
    return mounted &&
        generation == _loadGeneration &&
        identical(controller, _controller) &&
        controller.value.isInitialized;
  }

  void _updateVideoPlaying() {
    if (!mounted) return;
    final controller = _controller;
    ref.read(videoPlayingProvider.notifier).state =
        controller != null && controller.value.isInitialized;
  }

  /// Resolve and prepare video without ever pausing the audio timeline. For a
  /// quality change, the initialized controller remains visible until its
  /// replacement is ready. Track changes detach the obsolete controller first.
  Future<void> _load({bool preserveCurrent = false}) async {
    final generation = ++_loadGeneration;
    final requestedVideoId = widget.videoId;
    final handler = ref.read(audioHandlerProvider);
    final audio = handler;
    VideoPlayerController? candidate;

    await _suspendSync();
    if (!_isCurrentLoad(generation, requestedVideoId)) return;

    if (!preserveCurrent) {
      final obsolete = _controller;
      _controller = null;
      _updateVideoPlaying();
      if (obsolete != null) unawaited(_disposeController(obsolete));
    }

    try {
      final url = await ref.read(youtubeSourceProvider).resolveVideoOnlyUrl(
            requestedVideoId,
            preferredHeight: _preferredHeight,
          );
      if (!_isCurrentLoad(generation, requestedVideoId)) return;

      final next = VideoPlayerController.networkUrl(
        Uri.parse(url),
        httpHeaders: const {
          'User-Agent':
              'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
                  '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
        },
        videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
      );
      candidate = next;
      await next.initialize();
      if (!_isCurrentLoad(generation, requestedVideoId)) return;
      await next.setVolume(0.0);
      if (!_isCurrentLoad(generation, requestedVideoId)) return;

      // Audio can move while the stream resolves, so seek using its latest
      // position immediately before committing the candidate.
      final target = audio.position;
      if (target > Duration.zero) {
        await next.seekTo(target);
        if (!_isCurrentLoad(generation, requestedVideoId)) return;
      }
      if (audio.playing) {
        await next.play();
        if (!_isCurrentLoad(generation, requestedVideoId)) return;
      }

      final previous = _controller;
      if (!_isCurrentLoad(generation, requestedVideoId)) return;
      _controller = next;
      candidate = null;
      _stableTicks = 0;
      _bufferingTicks = 0;
      setState(() {
        _initializing = false;
        _error = null;
      });
      _updateVideoPlaying();
      _startSyncLoop(controller: next, generation: generation);
      if (previous != null && !identical(previous, next)) {
        unawaited(_disposeController(previous));
      }
    } catch (_) {
      unawaited(
        ref.read(diagnosticServiceProvider).warning(
          'Video stream failed to initialize',
          source: 'video',
          context: <String, Object?>{
            'preferredHeight': _preferredHeight,
          },
        ),
      );
      if (_isCurrentLoad(generation, requestedVideoId)) {
        final retained = _controller;
        setState(() {
          _initializing = false;
          _error = retained == null
              ? 'Video is unavailable right now. Please try again.'
              : null;
        });
        _updateVideoPlaying();
        if (retained != null && retained.value.isInitialized) {
          _startSyncLoop(controller: retained, generation: generation);
          _showVideoSnackBar(
            const SnackBar(
              content:
                  Text('Could not change video quality. Please try again.'),
            ),
          );
        }
      }
    } finally {
      final unused = candidate;
      if (unused != null) await unused.dispose();
    }
  }

  /// One serialized sync tick at a time. Each tick is bound to both the load
  /// generation and controller identity, so work from an old stream cannot act
  /// after a replacement. Small drift uses 0.97/1.03 speed correction; only a
  /// large drift seeks because seeking can discard buffered frames.
  void _startSyncLoop({
    required VideoPlayerController controller,
    required int generation,
  }) {
    _syncTimer?.cancel();
    _syncTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_syncInFlight != null ||
          !_isCurrentController(controller, generation)) {
        return;
      }
      late final Future<void> operation;
      operation = _syncTick(controller, generation);
      _syncInFlight = operation;
      unawaited(
        operation.whenComplete(() {
          if (identical(_syncInFlight, operation)) _syncInFlight = null;
        }),
      );
    });
  }

  Future<bool> _syncAction(
    VideoPlayerController controller,
    int generation,
    Future<void> Function() action,
  ) async {
    if (!_isCurrentController(controller, generation)) return false;
    try {
      await action();
    } catch (_) {
      return false;
    }
    return _isCurrentController(controller, generation);
  }

  Future<void> _syncTick(
    VideoPlayerController controller,
    int generation,
  ) async {
    if (!_isCurrentController(controller, generation)) return;
    final audio = ref.read(audioHandlerProvider);

    if (controller.value.isBuffering) {
      _bufferingTicks++;
      _stableTicks = 0;
      final current = await _syncAction(
        controller,
        generation,
        () => controller.setPlaybackSpeed(1.0),
      );
      if (!current) return;
      if (_qualityPreference == 0 &&
          _preferredHeight == 720 &&
          _bufferingTicks >= 4 &&
          _autoSwitchAllowed) {
        unawaited(_changeResolution(480, automatic: true));
      }
      return;
    }
    _bufferingTicks = 0;

    if (audio.playing && !controller.value.isPlaying) {
      final current = await _syncAction(
        controller,
        generation,
        controller.play,
      );
      if (!current) return;
    } else if (!audio.playing && controller.value.isPlaying) {
      final current = await _syncAction(
        controller,
        generation,
        controller.pause,
      );
      if (!current) return;
    }

    if (!_isCurrentController(controller, generation)) return;
    final signedDrift = controller.value.position.inMilliseconds -
        audio.position.inMilliseconds;
    final drift = signedDrift.abs();
    if (drift > 1200) {
      var current = await _syncAction(
        controller,
        generation,
        () => controller.seekTo(audio.position),
      );
      if (!current) return;
      current = await _syncAction(
        controller,
        generation,
        () => controller.setPlaybackSpeed(1.0),
      );
      if (!current) return;
      _stableTicks = 0;
      if (kDebugMode) debugPrint('[VideoSync] hard drift correction');
    } else if (drift > 180 && audio.playing) {
      final current = await _syncAction(
        controller,
        generation,
        () => controller.setPlaybackSpeed(signedDrift > 0 ? 0.97 : 1.03),
      );
      if (!current) return;
      _stableTicks = 0;
    } else {
      final current = await _syncAction(
        controller,
        generation,
        () => controller.setPlaybackSpeed(1.0),
      );
      if (!current) return;
      final bufferAhead = _bufferAhead(controller.value);
      if (bufferAhead >= const Duration(seconds: 8)) {
        _stableTicks++;
      } else {
        _stableTicks = 0;
      }
    }

    // Auto begins at 480p, then upgrades after about 20 seconds of healthy
    // playback and ample buffered video. A cooldown prevents oscillation.
    if (_isCurrentController(controller, generation) &&
        _qualityPreference == 0 &&
        _preferredHeight == 480 &&
        _stableTicks >= 40 &&
        _autoSwitchAllowed) {
      unawaited(_changeResolution(720, automatic: true));
    }
  }

  Duration _bufferAhead(VideoPlayerValue value) {
    final position = value.position;
    var end = position;
    for (final range in value.buffered) {
      if (range.start <= position && range.end > end) end = range.end;
    }
    return end > position ? end - position : Duration.zero;
  }

  bool get _autoSwitchAllowed =>
      DateTime.now().difference(_lastAutoSwitch) > const Duration(seconds: 35);

  Future<void> _suspendSync() async {
    _syncTimer?.cancel();
    _syncTimer = null;
    final inFlight = _syncInFlight;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {
        // Sync failures are non-fatal; a replacement may still proceed.
      }
      if (identical(_syncInFlight, inFlight)) _syncInFlight = null;
    }
  }

  Future<void> _closeFullscreen({
    VideoPlayerController? usingController,
  }) async {
    final route = _fullscreenRoute;
    if (route == null ||
        (usingController != null &&
            !identical(_fullscreenController, usingController))) {
      return;
    }

    final navigator = _fullscreenNavigator;
    final closed = _fullscreenClosed;
    _fullscreenRoute = null;
    _fullscreenNavigator = null;
    _fullscreenController = null;
    _fullscreenClosed = null;

    if (route.isActive && navigator != null && navigator.mounted) {
      navigator.removeRoute(route);
    }
    try {
      await closed;
    } catch (_) {
      // The route is already detached; controller disposal can continue.
    }
  }

  Future<void> _disposeController(VideoPlayerController controller) async {
    await _closeFullscreen(usingController: controller);
    await controller.dispose();
  }

  void _teardown() {
    _loadGeneration++;
    final syncStopped = _suspendSync();
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      unawaited(() async {
        await syncStopped;
        await _disposeController(controller);
      }());
    }
  }

  /// Change manual preference or perform an internal Auto adjustment. The old
  /// controller remains visible until the replacement is ready, so audio and
  /// UI never blank out during a normal quality switch.
  Future<void> _changeResolution(int choice, {bool automatic = false}) async {
    if (automatic && _switchingRes) return;

    final changeGeneration = ++_qualityChangeGeneration;
    if (_switchingRes) {
      // A newer manual choice invalidates a replacement already resolving.
      _loadGeneration++;
    }
    _switchingRes = true;
    final target = automatic ? choice : (choice == 0 ? 480 : choice);

    try {
      if (!automatic) {
        _qualityPreference = choice;
        await ref.read(videoQualityProvider.notifier).set(choice);
        if (!mounted || changeGeneration != _qualityChangeGeneration) return;
      }
      if (target == _preferredHeight && _controller != null) {
        if (!mounted || changeGeneration != _qualityChangeGeneration) return;
        final current = _controller!;
        setState(() {});
        if (current.value.isInitialized) {
          _startSyncLoop(
            controller: current,
            generation: _loadGeneration,
          );
          _updateVideoPlaying();
        }
        return;
      }

      if (!mounted || changeGeneration != _qualityChangeGeneration) return;
      _preferredHeight = target;
      _lastAutoSwitch = DateTime.now();
      setState(() {
        _initializing = _controller == null;
        _error = null;
      });
      await _load(preserveCurrent: true);
    } finally {
      if (changeGeneration == _qualityChangeGeneration) {
        _switchingRes = false;
        if (mounted) _resetHideTimer();
      }
    }
  }

  void _revealControls() {
    if (!mounted) return;
    setState(() => _showControls = true);
    _resetHideTimer();
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    if (!mounted) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  @override
  void dispose() {
    _contextActive = false;
    _scaffoldMessenger = null;
    _hideTimer?.cancel();
    _teardown();
    widget.onPositionChange?.call(Duration.zero);
    // In a ConsumerState, `ref` remains valid through dispose(); use it
    // directly rather than reaching into inherited widgets via `context`,
    // which is fragile during teardown.
    ref.read(videoPlayingProvider.notifier).state = false;
    super.dispose();
  }

  void _openFullscreen() {
    final controller = _controller;
    if (!mounted ||
        _fullscreenRoute != null ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }

    final navigator = Navigator.of(context);
    final route = PageRouteBuilder<void>(
      pageBuilder: (_, __, ___) => _FullscreenVideo(
        controller: controller,
        audioHandler: ref.read(audioHandlerProvider),
      ),
      opaque: true,
      transitionDuration: const Duration(milliseconds: 220),
      transitionsBuilder: (_, anim, __, child) =>
          FadeTransition(opacity: anim, child: child),
    );
    _fullscreenRoute = route;
    _fullscreenNavigator = navigator;
    _fullscreenController = controller;
    final closed = navigator.push<void>(route);
    _fullscreenClosed = closed;
    unawaited(
      closed.whenComplete(() {
        if (identical(_fullscreenRoute, route)) {
          _fullscreenRoute = null;
          _fullscreenNavigator = null;
          _fullscreenController = null;
          _fullscreenClosed = null;
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          color: Colors.black,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (_showControls) {
                setState(() => _showControls = false);
                _hideTimer?.cancel();
              } else {
                _revealControls();
              }
            },
            child: Stack(
              fit: StackFit.expand,
              children: [
                _content(),
                // Tap-to-reveal controls: resolution picker + fullscreen.
                // Hidden until the user taps the video, auto-hide after 3s.
                AnimatedOpacity(
                  opacity: _showControls ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 200),
                  child: IgnorePointer(
                    ignoring: !_showControls,
                    child: _controlsOverlay(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _controlsOverlay() {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.28),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Fullscreen — top-right.
          Positioned(
            top: 6,
            right: 6,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(20),
              ),
              child: IconButton(
                tooltip: 'Open fullscreen video',
                iconSize: 24,
                padding: const EdgeInsets.all(12),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.fullscreen, color: Colors.white),
                onPressed: _openFullscreen,
              ),
            ),
          ),
          // Resolution picker — bottom-center.
          Positioned(
            left: 0,
            right: 0,
            bottom: 8,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final h in _resOptions) ...[
                  _ResChip(
                    label: h == 0 ? 'Auto' : '${h}p',
                    selected: h == _qualityPreference,
                    onTap: () => _changeResolution(h),
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _content() {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            'Video unavailable\n$_error',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ),
      );
    }
    if (_initializing ||
        _controller == null ||
        !_controller!.value.isInitialized) {
      return const Center(
        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
      );
    }
    final controller = _controller!;
    return Center(
      child: AspectRatio(
        aspectRatio: controller.value.aspectRatio,
        child: VideoPlayer(controller),
      ),
    );
  }
}

/// A single resolution pill in the tap-to-reveal picker.
class _ResChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ResChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: '$label video quality',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          constraints: const BoxConstraints(minHeight: 48),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color:
                selected ? Colors.white : Colors.black.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: selected ? Colors.white : Colors.white38,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? Colors.black : Colors.white,
              fontSize: 12,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

/// Immersive, landscape-locked fullscreen view for the currently
/// loaded video. Reuses the same `VideoPlayerController` so we don't
/// re-download the stream. Tapping anywhere shows / hides controls.
class _FullscreenVideo extends StatefulWidget {
  final VideoPlayerController controller;
  final PlaybackController audioHandler;

  const _FullscreenVideo({
    required this.controller,
    required this.audioHandler,
  });

  @override
  State<_FullscreenVideo> createState() => _FullscreenVideoState();
}

class _FullscreenVideoState extends State<_FullscreenVideo> {
  bool _showControls = true;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersive);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _resetHideTimer();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    super.dispose();
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    if (_showControls) _resetHideTimer();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: _toggleControls,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: AspectRatio(
                aspectRatio: widget.controller.value.aspectRatio,
                child: VideoPlayer(widget.controller),
              ),
            ),
            if (_showControls)
              _FullscreenControls(
                audioHandler: widget.audioHandler,
                onClose: () => Navigator.of(context).pop(),
              ),
          ],
        ),
      ),
    );
  }
}

class _FullscreenControls extends StatelessWidget {
  final PlaybackController audioHandler;
  final VoidCallback onClose;

  const _FullscreenControls({
    required this.audioHandler,
    required this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.black.withValues(alpha: 0.6),
            Colors.transparent,
            Colors.transparent,
            Colors.black.withValues(alpha: 0.7),
          ],
          stops: const [0.0, 0.2, 0.7, 1.0],
        ),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white),
                  onPressed: onClose,
                ),
              ],
            ),
            const Spacer(),
            _FullscreenTransport(handler: audioHandler),
            const SizedBox(height: 12),
            _FullscreenScrubber(handler: audioHandler),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

class _FullscreenTransport extends StatelessWidget {
  final PlaybackController handler;
  const _FullscreenTransport({required this.handler});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<bool>(
      stream: handler.playingStream,
      initialData: handler.playing,
      builder: (context, snap) {
        final playing = snap.data ?? false;
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              iconSize: 42,
              icon: const Icon(Icons.skip_previous, color: Colors.white),
              onPressed: handler.skipToPrevious,
            ),
            const SizedBox(width: 24),
            Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
              ),
              child: IconButton(
                iconSize: 48,
                color: Colors.black,
                icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                onPressed: () => playing ? handler.pause() : handler.play(),
              ),
            ),
            const SizedBox(width: 24),
            IconButton(
              iconSize: 42,
              icon: const Icon(Icons.skip_next, color: Colors.white),
              onPressed: handler.skipToNext,
            ),
          ],
        );
      },
    );
  }
}

class _FullscreenScrubber extends StatefulWidget {
  final PlaybackController handler;
  const _FullscreenScrubber({required this.handler});

  @override
  State<_FullscreenScrubber> createState() => _FullscreenScrubberState();
}

class _FullscreenScrubberState extends State<_FullscreenScrubber> {
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<ProgressData>(
      stream: widget.handler.progressStream,
      builder: (context, snap) {
        final p = snap.data;
        final pos = p?.position ?? Duration.zero;
        final dur = p?.duration ?? Duration.zero;
        final actual = dur.inMilliseconds == 0
            ? 0.0
            : (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0);
        final value = _dragValue ?? actual;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              Text(_fmt(pos),
                  style: const TextStyle(color: Colors.white70, fontSize: 12)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 6),
                    activeTrackColor: Colors.white,
                    inactiveTrackColor: Colors.white24,
                    thumbColor: Colors.white,
                  ),
                  child: Slider(
                    value: value,
                    onChanged: (v) => setState(() => _dragValue = v),
                    onChangeEnd: (v) {
                      widget.handler.seek(Duration(
                        milliseconds: (v * dur.inMilliseconds).round(),
                      ));
                      Future.delayed(const Duration(milliseconds: 250), () {
                        if (mounted) setState(() => _dragValue = null);
                      });
                    },
                  ),
                ),
              ),
              Text(_fmt(dur),
                  style: const TextStyle(color: Colors.white70, fontSize: 12)),
            ],
          ),
        );
      },
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
