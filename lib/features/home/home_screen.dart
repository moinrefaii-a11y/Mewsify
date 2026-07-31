import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../widgets/eq_indicator.dart';
import '../../widgets/liked_songs_tile.dart';
import '../../widgets/track_actions_sheet.dart';
import '../../widgets/pressable.dart';
import '../../widgets/track_artwork.dart';
import '../../widgets/track_tile.dart';
import '../artist/artist_screen.dart';
import 'genre_chips.dart';

class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  /// All curated home feeds. Each one fires a YouTube search behind a
  /// FutureProvider.family and renders as a horizontal carousel. The
  /// list builds lazily — `SliverList.builder` only spins up a
  /// _CategoryFeed (and its network fetch) when the user scrolls it
  /// into view. No 10-parallel-search storm at app start.
  static const _feeds = <_Feed>[
    _Feed('Bollywood hits', 'bollywood new songs 2026'),
    _Feed('Hindi top tracks', 'hindi songs 2026'),
    _Feed('Telugu trending', 'telugu hit songs 2026'),
    _Feed('Tamil hits', 'tamil hit songs 2026'),
    _Feed('Punjabi vibes', 'punjabi hit songs 2026'),
    _Feed('Workout playlist', 'workout music 2026'),
    _Feed('Lo-fi & chill', 'lofi chill beats'),
    _Feed('Party anthems', 'party dance hits 2026'),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final trending = ref.watch(trendingProvider);
    final madeForYou = ref.watch(madeForYouProvider);
    final currentTrackId = ref.watch(
      currentTrackProvider.select((value) => value.valueOrNull?.id),
    );

    return SafeArea(
      child: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(trendingProvider);
          ref.invalidate(madeForYouProvider);
          ref.read(recentsNonceProvider.notifier).state++;
          for (final f in _feeds) {
            ref.invalidate(categoryFeedProvider(f.query));
          }
        },
        child: CustomScrollView(
          slivers: [
            const SliverToBoxAdapter(child: _Greeting()),

            // Quick-access grid — Spotify opens with a 2-column strip of
            // shortcuts (Liked Songs + most-recent tracks) for one-tap
            // resume. Snapshotted like Recently played so it doesn't
            // reshuffle under the finger.
            SliverToBoxAdapter(
              child: _QuickAccessGrid(currentTrackId: currentTrackId),
            ),

            // Recently played — snapshotted once per session so tapping
            // a card doesn't reorder the row under your finger (that
            // live-reshuffle was the confusing "clicked X, Y jumps"
            // behaviour). Refreshes on pull-to-refresh.
            SliverToBoxAdapter(
              child: _RecentlyPlayed(currentTrackId: currentTrackId),
            ),

            // Browse / mood tiles
            const SliverToBoxAdapter(child: _SectionHeader('Browse all')),
            const SliverToBoxAdapter(child: GenreChips()),

            // Top artists — round avatars, Spotify-style.
            const SliverToBoxAdapter(child: _SectionHeader('Popular artists')),
            const SliverToBoxAdapter(child: _TopArtists()),

            // Made for you
            SliverToBoxAdapter(
              child: ValueListenableBuilder(
                valueListenable: Hive.box<Track>('history').listenable(),
                builder: (_, __, ___) {
                  final history = ref.read(libraryProvider).history;
                  if (history.isEmpty) return const SizedBox.shrink();
                  return madeForYou.when(
                    loading: () => const SizedBox.shrink(),
                    error: (_, __) => const SizedBox.shrink(),
                    data: (tracks) {
                      if (tracks.isEmpty) return const SizedBox.shrink();
                      return _Carousel(
                        title: 'Made for you',
                        subtitle: 'Based on what you played recently',
                        tracks: tracks,
                        currentTrackId: currentTrackId,
                        size: _CarouselSize.large,
                      );
                    },
                  );
                },
              ),
            ),

            // Favorites
            SliverToBoxAdapter(
              child: ValueListenableBuilder(
                valueListenable: Hive.box<Track>('favorites').listenable(),
                builder: (_, __, ___) {
                  final favs =
                      ref.read(libraryProvider).favorites.take(12).toList();
                  if (favs.isEmpty) return const SizedBox.shrink();
                  return _Carousel(
                    title: 'Your favorites',
                    tracks: favs,
                    currentTrackId: currentTrackId,
                  );
                },
              ),
            ),

            // Curated language / category rows (Bollywood, Telugu, Tamil, Podcasts...)
            // SliverList.builder only constructs visible children, so
            // the network calls happen as the user scrolls — no
            // 10-search burst at app launch.
            SliverList.builder(
              itemCount: _feeds.length,
              itemBuilder: (_, i) => _CategoryFeed(
                feed: _feeds[i],
                currentTrackId: currentTrackId,
              ),
            ),

            // Trending
            const SliverToBoxAdapter(child: _SectionHeader('Trending now')),
            trending.when(
              loading: () => const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 60),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ),
              error: (e, _) => SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(
                    'Could not load trending: $e',
                    style: TextStyle(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.65),
                    ),
                  ),
                ),
              ),
              data: (tracks) {
                if (tracks.isEmpty) {
                  return SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        'Trending feed is empty right now. Pull to refresh.',
                        style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                  );
                }
                return SliverList.builder(
                  itemCount: tracks.length,
                  itemBuilder: (_, i) {
                    final t = tracks[i];
                    return TrackTile(
                      track: t,
                      isPlaying: currentTrackId == t.id,
                      onTap: () {
                        ref.read(audioHandlerProvider).playWithAutoplay(t);
                        ref.read(libraryProvider).recordPlay(t);
                      },
                      onLongPress: () => TrackActionsSheet.show(context, t),
                      onMore: () => TrackActionsSheet.show(context, t),
                    );
                  },
                );
              },
            ),

            const SliverToBoxAdapter(child: SizedBox(height: 100)),
          ],
        ),
      ),
    );
  }
}

class _Feed {
  final String title;
  final String query;
  const _Feed(this.title, this.query);
}

/// One curated horizontal row, lazy-loaded the first time the user
/// scrolls it into view.
class _CategoryFeed extends ConsumerWidget {
  final _Feed feed;
  final String? currentTrackId;
  const _CategoryFeed({required this.feed, required this.currentTrackId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(categoryFeedProvider(feed.query));
    return async.when(
      loading: () => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SectionHeader(feed.title),
          const SizedBox(
            height: 200,
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        ],
      ),
      error: (_, __) => const SizedBox.shrink(),
      data: (tracks) {
        if (tracks.isEmpty) return const SizedBox.shrink();
        return _Carousel(
          title: feed.title,
          tracks: tracks,
          currentTrackId: currentTrackId,
        );
      },
    );
  }
}

class _Greeting extends ConsumerWidget {
  const _Greeting();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hour = DateTime.now().hour;
    final greeting = hour < 12
        ? 'Good morning'
        : hour < 18
            ? 'Good afternoon'
            : 'Good evening';
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
      child: Row(
        children: [
          // Branded mini logo + name on the left
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  scheme.primary,
                  Color.lerp(scheme.primary, Colors.tealAccent, 0.5)!
                ],
              ),
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: scheme.primary.withValues(alpha: 0.4),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: const Icon(Icons.graphic_eq_rounded,
                color: Colors.white, size: 22),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  greeting,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                  ),
                ),
                Text(
                  'MewSify',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.6,
                    color: scheme.primary,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            icon:
                Icon(Icons.notifications_none_rounded, color: scheme.onSurface),
            onPressed: () {},
          ),
          IconButton(
            icon: Icon(Icons.history_rounded, color: scheme.onSurface),
            onPressed: () {},
          ),
        ],
      ),
    );
  }
}

/// Recently played — snapshots the history list so it stays stable
/// while you interact with it (tapping a card records a play, which
/// would otherwise reorder history and reshuffle this row). Re-snaps
/// only when the pull-to-refresh nonce changes.
class _RecentlyPlayed extends ConsumerStatefulWidget {
  final String? currentTrackId;
  const _RecentlyPlayed({required this.currentTrackId});

  @override
  ConsumerState<_RecentlyPlayed> createState() => _RecentlyPlayedState();
}

class _RecentlyPlayedState extends ConsumerState<_RecentlyPlayed> {
  late List<Track> _snapshot;

  @override
  void initState() {
    super.initState();
    _snapshot = ref.read(libraryProvider).history.take(12).toList();
  }

  @override
  Widget build(BuildContext context) {
    // Re-snapshot on pull-to-refresh.
    ref.listen(recentsNonceProvider, (_, __) {
      setState(() {
        _snapshot = ref.read(libraryProvider).history.take(12).toList();
      });
    });
    if (_snapshot.isEmpty) return const SizedBox.shrink();
    return _Carousel(
      title: 'Recently played',
      tracks: _snapshot,
      currentTrackId: widget.currentTrackId,
    );
  }
}

/// Spotify's home quick-access grid: a 2-column block of shortcut
/// tiles right under the greeting. The first tile is always the
/// purple-gradient "Liked Songs" shortcut; the rest are the most
/// recently played tracks so you can resume in one tap. The recents are
/// snapshotted on first build (and on pull-to-refresh) so tapping a tile
/// — which records a play and would reorder history — doesn't reshuffle
/// the grid under your finger.
class _QuickAccessGrid extends ConsumerStatefulWidget {
  final String? currentTrackId;
  const _QuickAccessGrid({required this.currentTrackId});

  @override
  ConsumerState<_QuickAccessGrid> createState() => _QuickAccessGridState();
}

class _QuickAccessGridState extends ConsumerState<_QuickAccessGrid> {
  late List<Track> _recents;

  @override
  void initState() {
    super.initState();
    // 5 recents + the Liked Songs tile = 6 cells (a tidy 3-row grid).
    _recents = ref.read(libraryProvider).history.take(5).toList();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(recentsNonceProvider, (_, __) {
      setState(() {
        _recents = ref.read(libraryProvider).history.take(5).toList();
      });
    });

    final tiles = <Widget>[
      const LikedSongsTile(),
      for (final t in _recents)
        _QuickTile(track: t, isCurrent: widget.currentTrackId == t.id),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: GridView.count(
        crossAxisCount: 2,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        // 56px tall tiles, wide aspect like Spotify's grid.
        childAspectRatio: 168 / 56,
        children: tiles,
      ),
    );
  }
}

/// One recent-track shortcut in the quick-access grid: small square
/// artwork + title, tinted when it's the current track.
class _QuickTile extends ConsumerWidget {
  final Track track;
  final bool isCurrent;
  const _QuickTile({required this.track, required this.isCurrent});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return Pressable(
      onTap: () {
        ref.read(audioHandlerProvider).playWithAutoplay(track);
        ref.read(libraryProvider).recordPlay(track);
      },
      onLongPress: () => TrackActionsSheet.show(context, track),
      child: Container(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(8),
        ),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            TrackArtwork(url: track.thumbnailUrl, width: 56, height: 56),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                track.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 12.5,
                  color: isCurrent ? scheme.primary : null,
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }
}

/// Spotify-style "Popular artists" row — round avatars for a curated
/// mix of international + Indian artists. Tapping opens the artist
/// page. Avatars are fetched lazily via `artistImageProvider`.
class _TopArtists extends StatelessWidget {
  const _TopArtists();

  static const _artists = <String>[
    // International
    'The Weeknd', 'Taylor Swift', 'Ed Sheeran', 'Drake', 'Dua Lipa',
    'Billie Eilish', 'Bruno Mars', 'Coldplay',
    // Indian
    'Arijit Singh', 'Shreya Ghoshal', 'A.R. Rahman', 'Diljit Dosanjh',
    'Neha Kakkar', 'Sonu Nigam', 'Pritam', 'Anirudh Ravichander',
  ];

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 150,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: _artists.length,
        separatorBuilder: (_, __) => const SizedBox(width: 14),
        itemBuilder: (_, i) => _ArtistAvatar(name: _artists[i]),
      ),
    );
  }
}

class _ArtistAvatar extends ConsumerWidget {
  final String name;
  const _ArtistAvatar({required this.name});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final imageAsync = ref.watch(artistImageProvider(name));
    final url = imageAsync.valueOrNull;
    return Pressable(
      onTap: () => Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ArtistScreen(artistName: name, seedThumbnail: url),
      )),
      child: SizedBox(
        width: 104,
        child: Column(
          children: [
            Container(
              width: 100,
              height: 100,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: scheme.surfaceContainerHigh,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.3),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: url == null
                  ? Icon(Icons.person,
                      size: 44, color: scheme.onSurface.withValues(alpha: 0.4))
                  : Image.network(
                      url,
                      fit: BoxFit.cover,
                      // Cap decode — artist avatar, never shown large.
                      cacheWidth: 264,
                      cacheHeight: 264,
                      errorBuilder: (_, __, ___) => Icon(Icons.person,
                          size: 44,
                          color: scheme.onSurface.withValues(alpha: 0.4)),
                    ),
            ),
            const SizedBox(height: 8),
            Text(
              name,
              maxLines: 1,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  const _SectionHeader(this.title, {this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.4)),
          if (subtitle != null) ...[
            const SizedBox(height: 2),
            Text(
              subtitle!,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context)
                    .colorScheme
                    .onSurface
                    .withValues(alpha: 0.6),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

enum _CarouselSize { regular, large }

class _Carousel extends StatelessWidget {
  final String title;
  final String? subtitle;
  final List<Track> tracks;
  final String? currentTrackId;
  final _CarouselSize size;
  const _Carousel({
    required this.title,
    this.subtitle,
    required this.tracks,
    required this.currentTrackId,
    this.size = _CarouselSize.regular,
  });

  @override
  Widget build(BuildContext context) {
    final cardSize = size == _CarouselSize.large ? 160.0 : 140.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SectionHeader(title, subtitle: subtitle),
        SizedBox(
          height: cardSize + 60,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemCount: tracks.length,
            itemBuilder: (_, i) {
              final t = tracks[i];
              final isCurrent = currentTrackId == t.id;
              return _CarouselCard(
                track: t,
                isCurrent: isCurrent,
                size: cardSize,
              );
            },
          ),
        ),
      ],
    );
  }
}

class _CarouselCard extends ConsumerWidget {
  final Track track;
  final bool isCurrent;
  final double size;
  const _CarouselCard({
    required this.track,
    required this.isCurrent,
    required this.size,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return Pressable(
      onTap: () {
        ref.read(audioHandlerProvider).playWithAutoplay(track);
        ref.read(libraryProvider).recordPlay(track);
      },
      onLongPress: () => TrackActionsSheet.show(context, track),
      child: SizedBox(
        width: size,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                children: [
                  TrackArtwork(
                    url: track.thumbnailUrl,
                    width: size,
                    height: size,
                  ),
                  if (isCurrent)
                    Positioned.fill(
                      child: Container(
                        color: Colors.black.withValues(alpha: 0.45),
                        child: Center(
                          child: Consumer(
                            builder: (context, ref, _) {
                              final playing =
                                  ref.watch(isPlayingProvider).valueOrNull ??
                                      false;
                              return EqIndicator(
                                size: 28,
                                color: scheme.primary,
                                playing: playing,
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              track.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 13,
                color: isCurrent ? scheme.primary : null,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              track.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: scheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
