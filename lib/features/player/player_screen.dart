import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../services/audio_handler.dart';
import '../../services/palette_service.dart';
import '../../services/pip_service.dart';
import '../../widgets/flowing_gradient.dart';
import '../../widgets/marquee_text.dart';
import '../../widgets/pressable.dart';
import '../../widgets/track_artwork.dart';
import 'crossfade_sheet.dart';
import 'lyrics_sheet.dart';
import 'queue_sheet.dart';
import 'sleep_timer_sheet.dart';
import 'video_view.dart';

// Note: video mode now uses a native video_player synced to just_audio,
// so there's no separate video timeline to reconcile on toggle.

/// Full-screen Now Playing UI: large artwork, title, scrubber, transport,
/// and an extras row for sleep timer / queue.
class PlayerScreen extends ConsumerWidget {
  const PlayerScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Only the scrubber consumes position updates; play/pause state uses the
    // dedicated playing stream so progress ticks never rebuild larger areas.
    final trackAsync = ref.watch(currentTrackProvider);

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: trackAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('$e')),
        data: (track) {
          if (track == null) {
            return const Center(child: Text('Nothing playing'));
          }
          return Stack(
            fit: StackFit.expand,
            children: [
              // Heavily-blurred album art behind everything for that
              // YMusic / Apple Music / Spotify Now Playing vibe.
              _BlurredBackdrop(url: track.thumbnailUrl),
              SafeArea(
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                  child: Column(
                    children: [
                      _Header(
                        onMore: () => _showTrackMenu(context, ref, track),
                        videoMode: ref.watch(videoModeProvider),
                        onToggleVideo: () {
                          // Native video mode: the audio player stays
                          // the master timeline the whole time; the
                          // video is just a synced visual layer on
                          // top. Toggling is a pure UI switch — no
                          // pausing, seeking, or restarts.
                          final newMode = !ref.read(videoModeProvider);
                          ref.read(videoModeProvider.notifier).state = newMode;
                          PipService.instance.setVideoMode(newMode);
                        },
                      ),
                      const SizedBox(height: 16),
                      Expanded(
                        child: Center(
                          child: ref.watch(videoModeProvider)
                              ? VideoView(
                                  key: ValueKey(track.sourceVideoId),
                                  videoId: track.sourceVideoId,
                                )
                              : AspectRatio(
                                  aspectRatio: 1,
                                  child: _Artwork(url: track.thumbnailUrl),
                                ),
                        ),
                      ),
                      const SizedBox(height: 24),
                      _TitleBlock(track: track),
                      const SizedBox(height: 16),
                      _Scrubber(
                        onSeek: (p) => ref.read(audioHandlerProvider).seek(p),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainer
                              .withValues(alpha: 0.42),
                          borderRadius: BorderRadius.circular(30),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        child: _Transport(
                          handler: ref.read(audioHandlerProvider),
                        ),
                      ),
                      const SizedBox(height: 8),
                      const _ExtrasRow(),
                      const SizedBox(height: 8),
                      const _UpNextPeek(),
                      const SizedBox(height: 4),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showTrackMenu(BuildContext context, WidgetRef ref, Track track) {
    final library = ref.read(libraryProvider);
    final isFav = library.isFavorite(track.id);

    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(isFav ? Icons.favorite : Icons.favorite_border),
              title: Text(isFav ? 'Remove from favorites' : 'Add to favorites'),
              onTap: () async {
                await library.toggleFavorite(track);
                if (context.mounted) Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.queue_music),
              title: const Text('Add to queue'),
              onTap: () async {
                await ref
                    .read(audioHandlerProvider)
                    .addQueueItem(track.toMediaItem());
                if (context.mounted) Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.playlist_play),
              title: const Text('Play next'),
              onTap: () async {
                await ref.read(audioHandlerProvider).playNext(track);
                if (context.mounted) Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.radio),
              title: const Text('Start radio from this track'),
              subtitle: const Text('Endless queue of related songs'),
              onTap: () async {
                await ref.read(audioHandlerProvider).startRadio(track);
                if (context.mounted) Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.share),
              title: const Text('Share'),
              onTap: () async {
                Navigator.pop(context);
                final url = 'https://youtu.be/${track.sourceVideoId}';
                final body =
                    '🎵 Listen to "${track.title}" by ${track.artist}\n\nOn MewSify  •  $url';
                await SharePlus.instance.share(
                  ShareParams(
                    text: body,
                    subject: '${track.title} — ${track.artist}',
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Spotify-style gradient backdrop. Caches the palette future so it
/// doesn't re-extract on every rebuild (which was causing the player
/// to freeze/stick when opening).
class _BlurredBackdrop extends ConsumerStatefulWidget {
  final String url;
  const _BlurredBackdrop({required this.url});

  @override
  ConsumerState<_BlurredBackdrop> createState() => _BlurredBackdropState();
}

class _BlurredBackdropState extends ConsumerState<_BlurredBackdrop> {
  late Future<MelodyPalette> _paletteFuture;

  @override
  void initState() {
    super.initState();
    _paletteFuture = PaletteService.instance.getPalette(widget.url);
  }

  @override
  void didUpdateWidget(covariant _BlurredBackdrop old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      _paletteFuture = PaletteService.instance.getPalette(widget.url);
    }
  }

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context).colorScheme.surface;
    final flowing = ref.watch(flowingGradientProvider);
    return FutureBuilder<MelodyPalette>(
      future: _paletteFuture,
      builder: (context, snap) {
        final palette = snap.data;
        // The shader remains an explicit opt-in. The default backdrop is a
        // static tonal gradient so opening Now Playing does no full-screen
        // blur, image filtering, or continuous animation work.
        if (flowing) {
          return AnimatedSwitcher(
            duration: const Duration(milliseconds: 700),
            child: palette == null
                ? ColoredBox(key: const ValueKey('base'), color: base)
                : FlowingGradient(
                    key: ValueKey(palette),
                    palette: palette,
                    base: base,
                  ),
          );
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 600),
              curve: Curves.easeOut,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0.0, 0.45, 1.0],
                  colors: [
                    (palette?.primary ?? base).withValues(alpha: 0.72),
                    Color.lerp(palette?.secondary ?? base, base, 0.4)
                            ?.withValues(alpha: 0.88) ??
                        base,
                    base,
                  ],
                ),
              ),
            ),
            // Static palette glows add depth without blur, tickers, or
            // continuous full-screen repainting.
            Positioned(
              top: -90,
              right: -100,
              child: Container(
                width: 290,
                height: 290,
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    colors: [
                      (palette?.secondary ?? base).withValues(alpha: 0.28),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Riverpod: the dominant-color palette of the currently playing
/// track's artwork. The player controls tint themselves to this so the
/// whole Now Playing screen is color-adaptive like Spotify / Apple.
final playerAccentProvider =
    FutureProvider.family<MelodyPalette, String>((ref, url) {
  if (url.isEmpty) {
    return const MelodyPalette(
      primary: Color(0xFF1DB954),
      secondary: Color(0xFF0F0F10),
      text: Colors.white,
    );
  }
  return PaletteService.instance.getPalette(url);
});

class _Header extends StatelessWidget {
  final VoidCallback onMore;
  final bool videoMode;
  final VoidCallback onToggleVideo;
  const _Header({
    required this.onMore,
    required this.videoMode,
    required this.onToggleVideo,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        IconButton(
          icon: const Icon(Icons.expand_more),
          onPressed: () => Navigator.pop(context),
        ),
        const Spacer(),
        const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'PLAYING FROM',
              style: TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.8,
                color: Colors.white60,
              ),
            ),
            SizedBox(height: 2),
            Text(
              'MewSify Radio',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.2,
              ),
            ),
          ],
        ),
        const Spacer(),
        // Video / photo mode toggle, like YMusic
        IconButton(
          tooltip: videoMode ? 'Switch to audio mode' : 'Switch to video mode',
          icon: Icon(
            videoMode ? Icons.audiotrack_rounded : Icons.smart_display_outlined,
            color: videoMode ? scheme.primary : null,
          ),
          onPressed: onToggleVideo,
        ),
        IconButton(icon: const Icon(Icons.more_horiz), onPressed: onMore),
      ],
    );
  }
}

/// Now Playing artwork with tactile swipe-to-skip and a Hero tag for the
/// smooth transition from the mini player.
///
/// While you drag horizontally the art follows your finger; releasing
/// past a small threshold (or with a flick) skips, and the art springs
/// back. When the track actually changes, the artwork cross-dissolves
/// (fade + gentle scale) instead of snapping — matching the title
/// crossfade for one cohesive, smooth transition.
class _Artwork extends ConsumerStatefulWidget {
  final String url;
  const _Artwork({required this.url});

  @override
  ConsumerState<_Artwork> createState() => _ArtworkState();
}

class _ArtworkState extends ConsumerState<_Artwork> {
  double _dragDx = 0;

  // Distance / flick thresholds that count as a deliberate skip.
  static const _skipDistance = 64.0;
  static const _flickVelocity = 400.0;

  @override
  Widget build(BuildContext context) {
    final handler = ref.read(audioHandlerProvider);
    return GestureDetector(
      onHorizontalDragUpdate: (d) => setState(() => _dragDx += d.delta.dx),
      onHorizontalDragEnd: (details) {
        final v = details.primaryVelocity ?? 0;
        if (_dragDx < -_skipDistance || v < -_flickVelocity) {
          HapticFeedback.selectionClick();
          handler.skipToNext();
        } else if (_dragDx > _skipDistance || v > _flickVelocity) {
          HapticFeedback.selectionClick();
          handler.skipToPrevious();
        }
        setState(() => _dragDx = 0);
      },
      child: Hero(
        tag: 'now-playing-art',
        child: Material(
          type: MaterialType.transparency,
          // Follows the finger while dragging (duration 0), springs back
          // smoothly on release.
          child: AnimatedContainer(
            duration: Duration(milliseconds: _dragDx == 0 ? 260 : 0),
            curve: Curves.easeOutCubic,
            transform: Matrix4.translationValues(_dragDx, 0, 0),
            transformAlignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.4),
                  blurRadius: 30,
                  offset: const Offset(0, 12),
                ),
              ],
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.12),
              ),
            ),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 350),
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: ScaleTransition(
                  scale: Tween(begin: 0.94, end: 1.0).animate(anim),
                  child: child,
                ),
              ),
              child: TrackArtwork(
                key: ValueKey(widget.url),
                url: widget.url,
                highRes: true,
                borderRadius: BorderRadius.circular(20),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TitleBlock extends ConsumerWidget {
  final Track track;
  const _TitleBlock({required this.track});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final library = ref.watch(libraryProvider);
    return ValueListenableBuilder(
      valueListenable: Hive.box<Track>('favorites').listenable(),
      builder: (context, _, __) {
        final isFav = library.isFavorite(track.id);
        return Row(
          children: [
            Expanded(
              // Crossfade the whole title/artist block when the track
              // changes, so switching songs dissolves instead of snapping
              // (Spotify's Now Playing does the same). Keyed by track id.
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 350),
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: child,
                ),
                child: Column(
                  key: ValueKey(track.id),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Marquee so long titles scroll into view instead of
                    // truncating with an ellipsis.
                    MarqueeText(
                      track.title,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.65),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            IconButton(
              iconSize: 28,
              icon: AnimatedSwitcher(
                duration: const Duration(milliseconds: 240),
                transitionBuilder: (child, anim) =>
                    ScaleTransition(scale: anim, child: child),
                child: Icon(
                  isFav ? Icons.favorite : Icons.favorite_border,
                  key: ValueKey(isFav),
                  color: isFav ? Theme.of(context).colorScheme.primary : null,
                ),
              ),
              onPressed: () {
                HapticFeedback.mediumImpact();
                library.toggleFavorite(track);
              },
            ),
          ],
        );
      },
    );
  }
}

class _Scrubber extends ConsumerStatefulWidget {
  final ValueChanged<Duration> onSeek;
  const _Scrubber({required this.onSeek});

  @override
  ConsumerState<_Scrubber> createState() => _ScrubberState();
}

class _ScrubberState extends ConsumerState<_Scrubber> {
  /// Local position used while the user is actively dragging — the
  /// real player won't have caught up yet, so without this the thumb
  /// would snap back during the drag.
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    // Same scrubber in video and audio modes — audio is the master
    // timeline that the video slaves to, so scrubbing here also scrubs
    // the video. We watch progress HERE (not in the parent) so a
    // per-second position tick repaints only the scrubber, not the whole
    // player + blurred backdrop.
    final progress = ref.watch(progressProvider).valueOrNull;
    final pos = progress?.position ?? Duration.zero;
    final dur = progress?.duration ?? Duration.zero;
    return _build(pos: pos, dur: dur, onSeek: widget.onSeek);
  }

  Widget _build({
    required Duration pos,
    required Duration dur,
    required ValueChanged<Duration> onSeek,
  }) {
    final actualValue = dur.inMilliseconds == 0
        ? 0.0
        : (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0);
    final value = _dragValue ?? actualValue;
    final displayPos = _dragValue == null
        ? pos
        : Duration(milliseconds: (_dragValue! * dur.inMilliseconds).round());

    // Color-adaptive scrubber — active track tints to the artwork.
    final track = ref.watch(currentTrackProvider).valueOrNull;
    Color? accent;
    if (track != null && track.thumbnailUrl.isNotEmpty) {
      final pal =
          ref.watch(playerAccentProvider(track.thumbnailUrl)).valueOrNull;
      if (pal != null) {
        final c = pal.primary;
        final lum = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b;
        accent = lum < 0.18 ? Color.lerp(c, Colors.white, 0.35) : c;
      }
    }

    return Column(
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            activeTrackColor: accent,
            thumbColor: accent,
          ),
          child: Slider(
            value: value,
            onChanged: (v) => setState(() => _dragValue = v),
            onChangeEnd: (v) {
              final target =
                  Duration(milliseconds: (v * dur.inMilliseconds).round());
              onSeek(target);
              // Hold the drag value briefly so the thumb doesn't snap
              // back before the player reports the new position.
              Future.delayed(const Duration(milliseconds: 250), () {
                if (mounted) setState(() => _dragValue = null);
              });
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(_fmt(displayPos), style: const TextStyle(fontSize: 12)),
              Text(_fmt(dur), style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ],
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}

class _Transport extends ConsumerStatefulWidget {
  final MelodyAudioHandler handler;
  const _Transport({required this.handler});

  @override
  ConsumerState<_Transport> createState() => _TransportState();
}

class _TransportState extends ConsumerState<_Transport>
    with SingleTickerProviderStateMixin {
  late final AnimationController _playAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );

  @override
  void dispose() {
    _playAnim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // The dedicated playing stream changes only when play state changes;
    // position ticks remain isolated to the scrubber.
    final playing = ref.watch(isPlayingProvider).valueOrNull ?? false;
    // Drive the play↔pause morph without a didUpdateWidget hop — sync the
    // controller to the latest playing state each build.
    if (playing &&
        _playAnim.status != AnimationStatus.forward &&
        _playAnim.value != 1.0) {
      _playAnim.forward();
    } else if (!playing &&
        _playAnim.status != AnimationStatus.reverse &&
        _playAnim.value != 0.0) {
      _playAnim.reverse();
    }
    final shuffle = ref.watch(shuffleModeProvider).valueOrNull ?? false;
    final repeat =
        ref.watch(repeatModeProvider).valueOrNull ?? PlaybackRepeat.off;

    // Color-adaptive accent: the big play button tints to the artwork's
    // dominant color (Spotify signature). Falls back to theme primary.
    final track = ref.watch(currentTrackProvider).valueOrNull;
    MelodyPalette? palette;
    if (track != null && track.thumbnailUrl.isNotEmpty) {
      palette = ref.watch(playerAccentProvider(track.thumbnailUrl)).valueOrNull;
    }
    final accent = _readableAccent(palette?.primary, scheme.primary);
    final onAccent = _isLight(accent) ? Colors.black : Colors.white;

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        IconButton(
          iconSize: 24,
          color: shuffle ? accent : null,
          icon: const Icon(Icons.shuffle),
          onPressed: () {
            HapticFeedback.selectionClick();
            widget.handler.toggleShuffle();
          },
        ),
        Semantics(
          button: true,
          label: 'Previous track',
          hint: 'Long press to rewind 10 seconds',
          child: GestureDetector(
            onLongPress: () => _seekRelative(const Duration(seconds: -10)),
            child: IconButton(
              tooltip: 'Previous · hold to rewind 10 seconds',
              iconSize: 36,
              icon: const Icon(Icons.skip_previous),
              onPressed: () {
                HapticFeedback.lightImpact();
                widget.handler.skipToPrevious();
              },
            ),
          ),
        ),
        Pressable(
          scale: 0.9,
          onTap: () {
            HapticFeedback.mediumImpact();
            playing ? widget.handler.pause() : widget.handler.play();
          },
          child: Container(
            decoration: BoxDecoration(
              color: accent,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: accent.withValues(alpha: 0.45),
                  blurRadius: 22,
                  spreadRadius: 1,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            padding: const EdgeInsets.all(20),
            child: AnimatedIcon(
              icon: AnimatedIcons.play_pause,
              progress: _playAnim,
              size: 38,
              color: onAccent,
            ),
          ),
        ),
        Semantics(
          button: true,
          label: 'Next track',
          hint: 'Long press to forward 10 seconds',
          child: GestureDetector(
            onLongPress: () => _seekRelative(const Duration(seconds: 10)),
            child: IconButton(
              tooltip: 'Next · hold to forward 10 seconds',
              iconSize: 36,
              icon: const Icon(Icons.skip_next),
              onPressed: () {
                HapticFeedback.lightImpact();
                widget.handler.skipToNext();
              },
            ),
          ),
        ),
        IconButton(
          iconSize: 24,
          color: repeat == PlaybackRepeat.off ? null : accent,
          icon: Icon(_repeatIcon(repeat)),
          onPressed: () {
            HapticFeedback.selectionClick();
            widget.handler.cycleRepeat();
          },
        ),
      ],
    );
  }

  Future<void> _seekRelative(Duration delta) async {
    HapticFeedback.mediumImpact();
    final player = widget.handler.rawPlayer;
    final maxMs = player.duration?.inMilliseconds ?? 1 << 53;
    final targetMs =
        (player.position + delta).inMilliseconds.clamp(0, maxMs).toInt();
    await widget.handler.seek(Duration(milliseconds: targetMs));
  }

  /// Nudge very dark / very light palette colors toward something with
  /// enough contrast against the dark player to be a usable button.
  Color _readableAccent(Color? c, Color fallback) {
    if (c == null) return fallback;
    final lum = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b;
    if (lum < 0.18) {
      // Too dark — lighten toward the fallback.
      return Color.lerp(c, Colors.white, 0.35) ?? fallback;
    }
    return c;
  }

  bool _isLight(Color c) => (0.299 * c.r + 0.587 * c.g + 0.114 * c.b) > 0.65;

  IconData _repeatIcon(PlaybackRepeat m) {
    switch (m) {
      case PlaybackRepeat.off:
      case PlaybackRepeat.all:
        return Icons.repeat;
      case PlaybackRepeat.one:
        return Icons.repeat_one;
    }
  }
}

class _ExtrasRow extends ConsumerWidget {
  const _ExtrasRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final timer = ref.watch(sleepTimerProvider).valueOrNull;
    return Row(
      children: [
        Expanded(
          child: _ExtraButton(
            icon: Icons.timer_outlined,
            label: timer != null ? 'On' : 'Sleep',
            active: timer != null,
            onTap: () => showModalBottomSheet(
              context: context,
              builder: (_) => const SleepTimerSheet(),
            ),
          ),
        ),
        Expanded(
          child: _ExtraButton(
            icon: Icons.multitrack_audio,
            label: 'Crossfade',
            onTap: () => CrossfadeSheet.show(context),
          ),
        ),
        Expanded(
          child: _ExtraButton(
            icon: Icons.lyrics_outlined,
            label: 'Lyrics',
            onTap: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              useSafeArea: true,
              backgroundColor: Colors.transparent,
              builder: (_) => const LyricsSheet(),
            ),
          ),
        ),
        Expanded(
          child: _ExtraButton(
            icon: Icons.queue_music_outlined,
            label: 'Queue',
            onTap: () => showModalBottomSheet(
              context: context,
              isScrollControlled: true,
              backgroundColor: scheme.surface,
              builder: (_) => const QueueSheet(),
            ),
          ),
        ),
      ],
    );
  }
}

class _ExtraButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  const _ExtraButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = active ? scheme.primary : scheme.onSurface;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Semantics(
        button: true,
        label: '$label player control',
        child: Tooltip(
          message: label,
          child: Material(
            color: active
                ? scheme.primary.withValues(alpha: 0.16)
                : scheme.surfaceContainer.withValues(alpha: 0.36),
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 56, minWidth: 48),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, color: color, size: 22),
                      const SizedBox(height: 3),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.fade,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: color,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// "Up next" preview row at the bottom of the Now Playing screen.
/// Shows the next 3 tracks in the queue with the artwork + title;
/// tapping a card jumps to that track, tapping the header opens the
/// full queue sheet.
class _UpNextPeek extends ConsumerWidget {
  const _UpNextPeek();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final handler = ref.read(audioHandlerProvider);
    // Watch the queue + current track so this rebuilds the moment the
    // queue changes (reorder, autoplay-append, shuffle) instead of
    // showing a stale "up next" until some unrelated rebuild.
    final queue = ref.watch(queueProvider).valueOrNull ?? const <Track>[];
    final currentTrack = ref.watch(currentTrackProvider).valueOrNull;
    if (queue.isEmpty || currentTrack == null) {
      return const SizedBox.shrink();
    }
    // Locate the current track by identity; queue order is play order.
    final currentIdx = queue.indexWhere((t) => t.id == currentTrack.id);
    final current = currentIdx >= 0 ? currentIdx : handler.currentIndex;
    if (current + 1 >= queue.length) {
      return const SizedBox.shrink();
    }
    final upNext = queue.skip(current + 1).take(3).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => showModalBottomSheet(
            context: context,
            isScrollControlled: true,
            backgroundColor: Theme.of(context).colorScheme.surface,
            builder: (_) => const QueueSheet(),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
            child: Row(
              children: [
                const Text(
                  'UP NEXT',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.4,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '· ${queue.length - current - 1}',
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: 0.6),
                  ),
                ),
                const Spacer(),
                Icon(
                  Icons.expand_less,
                  size: 18,
                  color: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.6),
                ),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 56,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: upNext.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final track = upNext[i];
              return Pressable(
                onTap: () => handler.skipToQueueItem(current + 1 + i),
                child: Container(
                  width: 220,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: CachedNetworkImage(
                          imageUrl: track.thumbnailUrl,
                          width: 44,
                          height: 44,
                          fit: BoxFit.cover,
                          // 44px up-next thumb → cap decode at 132px.
                          memCacheWidth: 132,
                          memCacheHeight: 132,
                          errorWidget: (_, __, ___) => Container(
                            width: 44,
                            height: 44,
                            color: Colors.black26,
                            child: const Icon(Icons.music_note, size: 20),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              track.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurface
                                    .withValues(alpha: 0.65),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
