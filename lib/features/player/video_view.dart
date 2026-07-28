import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/providers.dart';
import '../../services/audio_handler.dart';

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
  StreamSubscription<ProgressData>? _progressSub;

  /// Default to 360p — loads fast on mobile data and stays smooth on
  /// low-end phones. The user can bump it up via the tap-to-reveal
  /// resolution picker.
  int _preferredHeight = 360;

  /// The resolution options we surface in the picker. 360p is the
  /// default; 720p is the ceiling for the two-player sync approach
  /// (higher just costs bandwidth without a real quality win on a
  /// phone screen).
  static const List<int> _resOptions = [360, 480, 720];

  /// Tap-to-reveal overlay state. Controls (resolution picker +
  /// fullscreen button) are hidden until the user taps the video,
  /// then auto-hide after 3 s.
  bool _showControls = false;
  Timer? _hideTimer;

  /// Guards against overlapping reloads when the user taps several
  /// resolutions quickly.
  bool _switchingRes = false;

  @override
  void initState() {
    super.initState();
    _load();
    Future.microtask(() {
      if (mounted) ref.read(videoPlayingProvider.notifier).state = true;
    });
  }

  @override
  void didUpdateWidget(covariant VideoView old) {
    super.didUpdateWidget(old);
    if (old.videoId != widget.videoId) {
      _teardown();
      setState(() {
        _initializing = true;
        _error = null;
      });
      _load();
    }
  }

  Future<void> _load() async {
    final handler = ref.read(audioHandlerProvider);
    final audio = handler.rawPlayer;
    // Snapshot audio state *before* we pause it so we can restore
    // exactly what the user had (playing / paused, at what second).
    final wasPlaying = audio.playing;
    final targetPos = audio.position;

    try {
      // Pausing audio during the video load window keeps the two
      // timelines from drifting apart. Otherwise the audio would run
      // during the ~1 s it takes to fetch the video URL + initialize
      // the controller, and the video would spawn already-behind.
      if (wasPlaying) {
        try {
          await audio.pause();
        } catch (_) {}
      }

      final source = ref.read(youtubeSourceProvider);
      final url = await source.resolveVideoOnlyUrl(
        widget.videoId,
        preferredHeight: _preferredHeight,
      );
      final controller = VideoPlayerController.networkUrl(
        Uri.parse(url),
        httpHeaders: const {
          'User-Agent':
              'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
                  '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
        },
        videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
      );
      await controller.initialize();
      await controller.setVolume(0.0);
      if (!mounted) {
        controller.dispose();
        return;
      }
      _controller = controller;

      if (targetPos > Duration.zero) {
        await controller.seekTo(targetPos);
      }

      // Give the underlying player up to 1.2 s to finish buffering the
      // first video segment at the sought position. Polling here means
      // we launch playback the instant the frame is ready instead of
      // hard-waiting a fixed delay.
      final loadStart = DateTime.now();
      while (mounted &&
          controller.value.isBuffering &&
          DateTime.now().difference(loadStart) <
              const Duration(milliseconds: 1200)) {
        await Future.delayed(const Duration(milliseconds: 50));
      }

      if (!mounted) {
        controller.dispose();
        return;
      }

      setState(() => _initializing = false);

      // Now release both together — video first (already at the right
      // frame + buffered), then audio a tick later so the frame is
      // definitely on-screen when sound resumes.
      if (wasPlaying) {
        try {
          await controller.play();
        } catch (_) {}
        try {
          await audio.play();
        } catch (_) {}
      }
      _startSyncLoop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _initializing = false;
          _error = e.toString();
        });
      }
    } finally {
      // Safety net: if anything went wrong along the way and we ended
      // up with audio paused when the user actually wanted it playing,
      // resume it. Losing music silently is the worst outcome here.
      if (wasPlaying && !audio.playing) {
        try {
          await audio.play();
        } catch (_) {}
      }
    }
  }

  /// Runs while the widget is alive. Every 500 ms:
  ///   * mirrors audio play/pause onto the video
  ///   * corrects video position only when it's drifted > 900 ms, unless
  ///     the video is currently buffering (in which case we let it catch
  ///     up on its own instead of stacking seeks). Frequent small seeks
  ///     re-buffer a frame each time and were the cause of stutter, so a
  ///     slow sub-second drift is left alone.
  void _startSyncLoop() {
    _syncTimer?.cancel();
    final handler = ref.read(audioHandlerProvider);
    _progressSub = handler.progressStream.listen((_) {});
    // Check twice a second, but only *correct* when the video has
    // drifted a lot (>900 ms). Frequent small seeks were the cause of
    // the stutter/lag — each seekTo re-buffers a frame. A slow ~sub-
    // second drift over a song is imperceptible; we only step in when
    // it becomes obvious. Play/pause is still mirrored every tick.
    _syncTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      final controller = _controller;
      if (controller == null || !controller.value.isInitialized) return;
      if (controller.value.isBuffering) return;
      final audio = handler.rawPlayer;
      if (audio.playing && !controller.value.isPlaying) {
        try {
          await controller.play();
        } catch (_) {}
      } else if (!audio.playing && controller.value.isPlaying) {
        try {
          await controller.pause();
        } catch (_) {}
      }
      final videoMs = controller.value.position.inMilliseconds;
      final audioMs = audio.position.inMilliseconds;
      final drift = (videoMs - audioMs).abs();
      if (drift > 900) {
        try {
          await controller.seekTo(audio.position);
        } catch (_) {}
        if (kDebugMode) debugPrint('[VideoSync] corrected drift ${drift}ms');
      }
    });
  }

  void _teardown() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _progressSub?.cancel();
    _progressSub = null;
    _controller?.dispose();
    _controller = null;
  }

  /// Switch to a new resolution. Tears down the current controller and
  /// reloads the video-only stream at [height]. Audio is the master
  /// timeline, so `_load()` re-seeks the fresh video to the audio's
  /// current position — playback continues without interruption.
  Future<void> _changeResolution(int height) async {
    if (_switchingRes || height == _preferredHeight) {
      _resetHideTimer();
      return;
    }
    _switchingRes = true;
    setState(() {
      _preferredHeight = height;
      _initializing = true;
      _error = null;
    });
    _teardown();
    await _load();
    _switchingRes = false;
    _resetHideTimer();
  }

  void _revealControls() {
    setState(() => _showControls = true);
    _resetHideTimer();
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  @override
  void dispose() {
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
    if (controller == null || !controller.value.isInitialized) return;
    Navigator.of(context).push(
      PageRouteBuilder(
        pageBuilder: (_, __, ___) => _FullscreenVideo(
          controller: controller,
          audioHandler: ref.read(audioHandlerProvider),
        ),
        opaque: true,
        transitionDuration: const Duration(milliseconds: 220),
        transitionsBuilder: (_, anim, __, child) =>
            FadeTransition(opacity: anim, child: child),
      ),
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
                tooltip: 'Fullscreen',
                iconSize: 20,
                padding: const EdgeInsets.all(6),
                constraints: const BoxConstraints(),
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
                    label: '${h}p',
                    selected: h == _preferredHeight,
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
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? Colors.white
              : Colors.black.withValues(alpha: 0.5),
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
    );
  }
}

/// Immersive, landscape-locked fullscreen view for the currently
/// loaded video. Reuses the same `VideoPlayerController` so we don't
/// re-download the stream. Tapping anywhere shows / hides controls.
class _FullscreenVideo extends StatefulWidget {
  final VideoPlayerController controller;
  final MelodyAudioHandler audioHandler;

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
  final MelodyAudioHandler audioHandler;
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
  final MelodyAudioHandler handler;
  const _FullscreenTransport({required this.handler});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<bool>(
      stream: handler.playingStream,
      initialData: handler.rawPlayer.playing,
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
                onPressed: () =>
                    playing ? handler.pause() : handler.play(),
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
  final MelodyAudioHandler handler;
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
                  style: const TextStyle(
                      color: Colors.white70, fontSize: 12)),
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
                  style: const TextStyle(
                      color: Colors.white70, fontSize: 12)),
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
