import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/providers.dart';
import '../features/player/player_screen.dart';

/// Persistent strip above the bottom nav. Spotify-style gestures:
///  - tap anywhere       → open full Now Playing (slide-from-bottom)
///  - swipe up           → open full Now Playing
///  - swipe left / right → next / previous track
///  - tap play/pause     → toggle playback
///
/// We split the progress bar and play/pause icon into separate
/// ConsumerWidgets so frequent position events don't rebuild the
/// whole row (smoothness win).
class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final track = ref.watch(currentTrackProvider).valueOrNull;
    if (track == null) return const SizedBox.shrink();

    final handler = ref.read(audioHandlerProvider);

    // Color-adaptive surface: tint the strip toward the current track's
    // album-art palette, like Spotify's mini player. We reuse the same
    // cached palette the full player uses (playerAccentProvider) so there's
    // no extra extraction, and blend it heavily toward the neutral surface
    // so the title/artist text stays readable. Material animates the color
    // change for us, so it cross-fades smoothly on every track change.
    final base = Theme.of(context).colorScheme.surfaceContainerHigh;
    Color surface = base;
    if (track.thumbnailUrl.isNotEmpty) {
      final pal =
          ref.watch(playerAccentProvider(track.thumbnailUrl)).valueOrNull;
      if (pal != null) {
        surface = Color.lerp(base, pal.secondary, 0.35) ?? base;
      }
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: RepaintBoundary(
        child: Material(
          color: surface,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          animationDuration: const Duration(milliseconds: 300),
          child: InkWell(
            onTap: () => _openPlayer(context),
            child: GestureDetector(
              onVerticalDragEnd: (details) {
                final v = details.primaryVelocity ?? 0;
                if (v < -250) {
                  _openPlayer(context);
                } else if (v > 250) {
                  // Swipe down = dismiss the mini player (stop + clear).
                  handler.dismiss();
                }
              },
              onHorizontalDragEnd: (details) {
                final v = details.primaryVelocity ?? 0;
                if (v < -250) {
                  handler.skipToNext();
                } else if (v > 250) {
                  handler.skipToPrevious();
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const _MiniProgressBar(),
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(
                      children: [
                        Hero(
                          tag: 'now-playing-art',
                          child: Material(
                            type: MaterialType.transparency,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: CachedNetworkImage(
                                imageUrl: track.thumbnailUrl,
                                width: 44,
                                height: 44,
                                fit: BoxFit.cover,
                                // 44px tile → cap decode at 132px (≈3× DPR) so
                                // we don't rasterize a full-res JPEG here.
                                memCacheWidth: 132,
                                memCacheHeight: 132,
                                errorWidget: (_, __, ___) =>
                                    const Icon(Icons.music_note),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600),
                              ),
                              Text(
                                track.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurface
                                      .withValues(alpha: 0.6),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const _MiniPlayPauseButton(),
                        IconButton(
                          icon: const Icon(Icons.skip_next),
                          onPressed: () {
                            HapticFeedback.lightImpact();
                            handler.skipToNext();
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Spotify-style expand.
  ///
  /// We use a container-transform route: the artwork is heroed, and a
  /// custom transition scales + translates the entire full player up
  /// from the bottom while the mini-player's row fades out. Draggable
  /// close is handled inside PlayerScreen via its Navigator.pop on the
  /// down-chevron and — for a real Spotify feel — a vertical drag.
  void _openPlayer(BuildContext context) {
    Navigator.of(context).push(
      PageRouteBuilder(
        // Opaque so the mini player + home aren't composited underneath
        // during the animation (that overlap was the "old player still
        // there" jank + extra GPU cost). A plain slide-up is lighter
        // than the previous slide+scale+fade stack — smoother,
        // especially in video mode where the player is already busy
        // initialising the video.
        opaque: true,
        transitionDuration: const Duration(milliseconds: 300),
        reverseTransitionDuration: const Duration(milliseconds: 250),
        pageBuilder: (_, __, ___) => const _DraggablePlayer(),
        transitionsBuilder: (_, animation, __, child) {
          final slide = Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).animate(
              CurvedAnimation(parent: animation, curve: Curves.easeOutCubic));
          return SlideTransition(position: slide, child: child);
        },
      ),
    );
  }
}

/// Wraps [PlayerScreen] in a `GestureDetector` that closes the route
/// when the user drags the view down more than a small threshold —
/// mirroring the Spotify / Apple Music vertical dismiss gesture.
class _DraggablePlayer extends StatefulWidget {
  const _DraggablePlayer();

  @override
  State<_DraggablePlayer> createState() => _DraggablePlayerState();
}

class _DraggablePlayerState extends State<_DraggablePlayer>
    with SingleTickerProviderStateMixin {
  double _dragOffset = 0.0;

  // Dismiss when the user has either dragged far enough OR let go with a
  // firm downward flick — Spotify closes on a fast flick even if it's
  // short. Flick velocity is captured on drag end.
  static const _dismissThreshold = 90.0;
  static const _flingVelocity = 700.0;

  @override
  Widget build(BuildContext context) {
    // Translate the whole player during the drag so it visually follows
    // the user's finger; when they let go we either dismiss (if past the
    // distance threshold or flung) or spring back.
    //
    // The gesture is accepted anywhere on the player, not just the top
    // strip: the player body has no vertical scroll of its own (only the
    // horizontal Up-Next / queue lists), so a vertical drag can only mean
    // "dismiss". `_dragOffset` is clamped at 0, so upward drags do nothing.
    return GestureDetector(
      onVerticalDragUpdate: (details) {
        setState(() {
          _dragOffset = math.max(0, _dragOffset + details.delta.dy);
        });
      },
      onVerticalDragEnd: (details) {
        final v = details.primaryVelocity ?? 0;
        if (_dragOffset > _dismissThreshold || v > _flingVelocity) {
          Navigator.of(context).pop();
        } else {
          setState(() => _dragOffset = 0);
        }
      },
      child: AnimatedContainer(
        duration: Duration(milliseconds: _dragOffset == 0 ? 220 : 0),
        curve: Curves.easeOutCubic,
        transform: Matrix4.translationValues(0, _dragOffset, 0),
        child: const PlayerScreen(),
      ),
    );
  }
}

class _MiniProgressBar extends ConsumerWidget {
  const _MiniProgressBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(progressProvider).valueOrNull;
    final percent = progress == null || progress.duration.inMilliseconds == 0
        ? 0.0
        : (progress.position.inMilliseconds / progress.duration.inMilliseconds)
            .clamp(0.0, 1.0);
    return RepaintBoundary(
      child: LinearProgressIndicator(
        value: percent,
        minHeight: 2,
        backgroundColor: Colors.transparent,
      ),
    );
  }
}

class _MiniPlayPauseButton extends ConsumerStatefulWidget {
  const _MiniPlayPauseButton();

  @override
  ConsumerState<_MiniPlayPauseButton> createState() =>
      _MiniPlayPauseButtonState();
}

class _MiniPlayPauseButtonState extends ConsumerState<_MiniPlayPauseButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );

  @override
  void dispose() {
    _animCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playing = ref.watch(isPlayingProvider).valueOrNull ?? false;
    final handler = ref.read(audioHandlerProvider);

    // Sync the morph controller to the latest state without over-driving
    // it every rebuild (a bare forward()/reverse() on each progress tick
    // restarted the animation and fought itself).
    if (playing &&
        _animCtrl.status != AnimationStatus.forward &&
        _animCtrl.value != 1.0) {
      _animCtrl.forward();
    } else if (!playing &&
        _animCtrl.status != AnimationStatus.reverse &&
        _animCtrl.value != 0.0) {
      _animCtrl.reverse();
    }

    return IconButton(
      icon: AnimatedIcon(
        icon: AnimatedIcons.play_pause,
        progress: _animCtrl,
      ),
      onPressed: () {
        HapticFeedback.mediumImpact();
        playing ? handler.pause() : handler.play();
      },
    );
  }
}
