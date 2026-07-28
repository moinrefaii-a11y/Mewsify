import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../widgets/track_actions_sheet.dart';
import '../../widgets/track_tile.dart';

/// Spotify's signature "Liked Songs" view: a purple-gradient header that
/// fades into the page, a big Play / Shuffle pair, and the full list of
/// favorited tracks below. Backed by the same favorites box as the
/// Library tab, so it stays in sync live.
class LikedSongsScreen extends ConsumerWidget {
  const LikedSongsScreen({super.key});

  /// Spotify's Liked Songs gradient runs violet → indigo. We keep this
  /// as the shared brand color for the tile + header so they read as the
  /// same object.
  static const gradientTop = Color(0xFF4B0082);
  static const gradientBottom = Color(0xFF7B2FF7);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: ValueListenableBuilder(
        valueListenable: Hive.box<Track>('favorites').listenable(),
        builder: (_, __, ___) {
          final favorites = ref.read(libraryProvider).favorites;
          final currentTrack = ref.watch(currentTrackProvider).valueOrNull;
          return CustomScrollView(
            slivers: [
              SliverAppBar(
                expandedHeight: 260,
                pinned: true,
                foregroundColor: Colors.white,
                flexibleSpace: FlexibleSpaceBar(
                  title: const Text(
                    'Liked Songs',
                    style: TextStyle(
                        fontWeight: FontWeight.w800, color: Colors.white),
                  ),
                  titlePadding: const EdgeInsetsDirectional.only(
                      start: 56, bottom: 16, end: 16),
                  background: _LikedHeader(count: favorites.length),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${favorites.length} ${favorites.length == 1 ? "song" : "songs"}',
                          style: TextStyle(
                            color: scheme.onSurface.withValues(alpha: 0.65),
                            fontSize: 13,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.shuffle_rounded),
                        onPressed: favorites.isEmpty
                            ? null
                            : () {
                                HapticFeedback.mediumImpact();
                                final shuffled = [...favorites]..shuffle();
                                ref
                                    .read(audioHandlerProvider)
                                    .setQueue(shuffled);
                              },
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: const Text('Play'),
                        onPressed: favorites.isEmpty
                            ? null
                            : () {
                                HapticFeedback.mediumImpact();
                                ref
                                    .read(audioHandlerProvider)
                                    .setQueue(favorites);
                              },
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 36),
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (favorites.isEmpty)
                const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(40),
                    child: Center(
                      child: Text(
                        'Songs you like will collect here.\nTap the heart on any track to add it.',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                )
              else
                SliverList.builder(
                  itemCount: favorites.length,
                  itemBuilder: (_, i) {
                    final t = favorites[i];
                    return TrackTile(
                      track: t,
                      isPlaying: currentTrack?.id == t.id,
                      onTap: () {
                        ref
                            .read(audioHandlerProvider)
                            .setQueue(favorites, startIndex: i);
                        ref.read(libraryProvider).recordPlay(t);
                      },
                      onLongPress: () => TrackActionsSheet.show(context, t),
                      onMore: () => TrackActionsSheet.show(context, t),
                    );
                  },
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 100)),
            ],
          );
        },
      ),
    );
  }
}

class _LikedHeader extends StatelessWidget {
  final int count;
  const _LikedHeader({required this.count});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0.0, 0.7, 1.0],
              colors: [
                LikedSongsScreen.gradientBottom,
                Color.lerp(LikedSongsScreen.gradientTop, scheme.surface, 0.5)!,
                scheme.surface,
              ],
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.only(top: 56, bottom: 64),
          child: Center(
            child: Icon(Icons.favorite_rounded, color: Colors.white, size: 72),
          ),
        ),
      ],
    );
  }
}
