import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../data/sources/youtube_source.dart';
import '../../services/palette_service.dart';
import '../../widgets/track_actions_sheet.dart';
import '../../widgets/track_tile.dart';

/// Artist / channel page.
///
/// If a [channelId] is supplied we treat this as a real YouTube channel
/// and fetch the channel's actual uploads (upload dates, view counts,
/// avatar, subscriber count) via youtube_explode_dart. Otherwise we
/// fall back to a music-oriented Spotify-style artist page driven by
/// a name search.
class ArtistScreen extends ConsumerStatefulWidget {
  final String artistName;
  final String? seedThumbnail;
  final String? channelId;

  const ArtistScreen({
    super.key,
    required this.artistName,
    this.seedThumbnail,
    this.channelId,
  });

  @override
  ConsumerState<ArtistScreen> createState() => _ArtistScreenState();
}

class _ArtistScreenState extends ConsumerState<ArtistScreen> {
  late Future<List<Track>> _future;
  Future<ChannelMeta?>? _channelMetaFuture;

  @override
  void initState() {
    super.initState();
    final source = ref.read(youtubeSourceProvider);
    if (widget.channelId != null) {
      _future = source.channelUploads(widget.channelId!, limit: 50);
      _channelMetaFuture = source.channelInfo(widget.channelId!);
    } else {
      _future = source.search(widget.artistName, limit: 40);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: FutureBuilder<List<Track>>(
        future: _future,
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final tracks = snap.data ?? [];
          // If this is a real channel we trust the API's uploads
          // straight through — no name filtering — because the channel
          // definition IS the ground truth.
          final theirTracks = widget.channelId != null
              ? tracks
              : () {
                  final lowered = widget.artistName.toLowerCase();
                  return tracks
                      .where((t) =>
                          t.artist.toLowerCase().contains(lowered) ||
                          lowered.contains(t.artist.toLowerCase()))
                      .toList();
                }();

          return CustomScrollView(
            slivers: [
              SliverAppBar(
                expandedHeight: 340,
                pinned: true,
                stretch: true,
                backgroundColor: Theme.of(context).colorScheme.surface,
                flexibleSpace: FutureBuilder<ChannelMeta?>(
                  future: _channelMetaFuture,
                  builder: (context, metaSnap) {
                    final meta = metaSnap.data;
                    final heroUrl = meta?.avatarUrl ??
                        (theirTracks.isNotEmpty
                            ? theirTracks.first.thumbnailUrl
                            : (widget.seedThumbnail ?? ''));
                    return _ArtistHero(
                      name: meta?.title ?? widget.artistName,
                      imageUrl: heroUrl,
                      trackCount: theirTracks.length,
                      subscribers: meta?.subscribers,
                    );
                  },
                ),
              ),
              SliverToBoxAdapter(
                child: _ActionRow(
                  onPlayAll: () {
                    if (theirTracks.isEmpty) return;
                    ref.read(audioHandlerProvider).setQueue(theirTracks);
                    ref.read(libraryProvider).recordPlay(theirTracks.first);
                  },
                  onShuffle: () {
                    if (theirTracks.isEmpty) return;
                    final shuffled = [...theirTracks]..shuffle();
                    ref.read(audioHandlerProvider).setQueue(shuffled);
                    ref.read(libraryProvider).recordPlay(shuffled.first);
                  },
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                sliver: SliverToBoxAdapter(
                  child: Text(
                    widget.channelId != null ? 'Videos' : 'Popular',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
              if (theirTracks.isEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(40),
                    child: Center(
                      child: Text(
                        'No tracks found for ${widget.artistName}.',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                  ),
                )
              else ...[
                SliverList.builder(
                  itemCount: theirTracks.length,
                  itemBuilder: (_, i) {
                    final t = theirTracks[i];
                    return TrackTile(
                      track: t,
                      wide: true,
                      onTap: () {
                        ref.read(audioHandlerProvider).playWithAutoplay(t);
                        ref.read(libraryProvider).recordPlay(t);
                      },
                      onLongPress: () => TrackActionsSheet.show(context, t),
                      onMore: () => TrackActionsSheet.show(context, t),
                    );
                  },
                ),
                _SimilarArtistsSection(seedTrack: theirTracks.first),
              ],
              const SliverToBoxAdapter(child: SizedBox(height: 100)),
            ],
          );
        },
      ),
    );
  }
}

class _ArtistHero extends StatelessWidget {
  final String name;
  final String imageUrl;
  final int trackCount;
  final int? subscribers;

  const _ArtistHero({
    required this.name,
    required this.imageUrl,
    required this.trackCount,
    this.subscribers,
  });

  String? _subCaption() {
    final s = subscribers;
    if (s == null || s <= 0) return null;
    if (s >= 1000000) {
      return '${(s / 1000000).toStringAsFixed(1)}M subscribers';
    }
    if (s >= 1000) return '${(s / 1000).toStringAsFixed(1)}K subscribers';
    return '$s subscribers';
  }

  @override
  Widget build(BuildContext context) {
    // LayoutBuilder lets us compute how "collapsed" the header is so
    // we can fade the big centred avatar out and the pinned title in
    // as the user scrolls up — the Spotify parallax-collapse feel.
    return LayoutBuilder(
      builder: (context, constraints) {
        final settings = context
            .dependOnInheritedWidgetOfExactType<FlexibleSpaceBarSettings>();
        final deltaExtent = (settings?.maxExtent ?? 340) -
            (settings?.minExtent ?? kToolbarHeight);
        final current = (settings?.currentExtent ?? 340) -
            (settings?.minExtent ?? kToolbarHeight);
        // 1.0 = fully expanded, 0.0 = collapsed.
        final t = deltaExtent <= 0 ? 0.0 : (current / deltaExtent).clamp(0.0, 1.0);

        return FlexibleSpaceBar(
          title: Opacity(
            // Title only appears once we're mostly collapsed.
            opacity: (1 - t).clamp(0.0, 1.0) > 0.6
                ? ((1 - t) - 0.6) / 0.4
                : 0.0,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          titlePadding:
              const EdgeInsetsDirectional.only(start: 56, bottom: 16, end: 16),
          centerTitle: false,
          background: FutureBuilder<MelodyPalette>(
            future: imageUrl.isEmpty
                ? Future.value(const MelodyPalette(
                    primary: Color(0xFF1DB954),
                    secondary: Color(0xFF0F0F10),
                    text: Colors.white,
                  ))
                : PaletteService.instance.getPalette(imageUrl),
            builder: (context, snap) {
              final palette = snap.data;
              final surface = Theme.of(context).colorScheme.surface;
              return Stack(
                fit: StackFit.expand,
                children: [
                  // 1) Blurred artwork fills the whole header (parallax
                  //    hero), tinted down so text stays legible.
                  if (imageUrl.isNotEmpty)
                    Transform.scale(
                      // Slight over-scale + shift for a parallax feel as
                      // the header collapses.
                      scale: 1.1 + (1 - t) * 0.15,
                      child: RepaintBoundary(
                        // Bake the 28-sigma blur into a cached texture once;
                        // the scroll-driven Transform.scale above then just
                        // pans/zooms it, instead of re-blurring the header
                        // every collapse frame.
                        child: ImageFiltered(
                          imageFilter:
                              ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                          child: CachedNetworkImage(
                            imageUrl: imageUrl,
                            fit: BoxFit.cover,
                            memCacheWidth: 320,
                            errorWidget: (_, __, ___) =>
                                const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ),
                  // 2) Palette gradient scrim → fades into the page bg.
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          (palette?.primary ?? const Color(0xFF1DB954))
                              .withValues(alpha: 0.55),
                          surface.withValues(alpha: 0.55),
                          surface,
                        ],
                        stops: const [0.0, 0.6, 1.0],
                      ),
                    ),
                  ),
                  // 3) Centred avatar + caption, fading out as we scroll.
                  Opacity(
                    opacity: t,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 56, bottom: 46),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.start,
                        children: [
                          Container(
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                    color: Colors.black54,
                                    blurRadius: 28,
                                    offset: Offset(0, 10)),
                              ],
                            ),
                            child: ClipOval(
                              child: imageUrl.isEmpty
                                  ? Container(
                                      width: 156,
                                      height: 156,
                                      color: Colors.black26,
                                      child: const Icon(Icons.person,
                                          size: 64, color: Colors.white70),
                                    )
                                  : CachedNetworkImage(
                                      imageUrl: imageUrl,
                                      width: 156,
                                      height: 156,
                                      fit: BoxFit.cover,
                                      memCacheWidth: 468,
                                      memCacheHeight: 468,
                                      errorWidget: (_, __, ___) => Container(
                                        width: 156,
                                        height: 156,
                                        color: Colors.black26,
                                        child:
                                            const Icon(Icons.person, size: 64),
                                      ),
                                    ),
                            ),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 24,
                              fontWeight: FontWeight.w900,
                              letterSpacing: -0.5,
                            ),
                          ),
                          if (_subCaption() != null) ...[
                            const SizedBox(height: 4),
                            Text(
                              _subCaption()!,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}

class _ActionRow extends StatelessWidget {
  final VoidCallback onPlayAll;
  final VoidCallback onShuffle;
  const _ActionRow({required this.onPlayAll, required this.onShuffle});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
      child: Row(
        children: [
          IconButton(
            iconSize: 28,
            icon: const Icon(Icons.shuffle_rounded),
            onPressed: onShuffle,
            color: scheme.onSurface.withValues(alpha: 0.8),
          ),
          const Spacer(),
          FloatingActionButton(
            heroTag: 'artistPlayAll',
            backgroundColor: scheme.primary,
            onPressed: onPlayAll,
            child: const Icon(Icons.play_arrow_rounded, size: 32),
          ),
        ],
      ),
    );
  }
}


/// "Fans also like" section. Walks the related videos for the seed
/// track, dedupes by artist name, and renders a horizontal grid of
/// circular avatars that open into another ArtistScreen on tap.
class _SimilarArtistsSection extends ConsumerWidget {
  final Track seedTrack;
  const _SimilarArtistsSection({required this.seedTrack});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SliverToBoxAdapter(
      child: FutureBuilder<List<Track>>(
        future: ref.read(youtubeSourceProvider).related(seedTrack.sourceVideoId, limit: 30),
        builder: (context, snap) {
          if (!snap.hasData) return const SizedBox.shrink();
          final tracks = snap.data!;
          // Dedupe by artist (lowercase) and skip the current artist.
          final seen = <String>{seedTrack.artist.toLowerCase()};
          final similar = <Track>[];
          for (final t in tracks) {
            final key = t.artist.toLowerCase();
            if (key.isEmpty || key == 'unknown') continue;
            if (seen.add(key)) similar.add(t);
          }
          if (similar.isEmpty) return const SizedBox.shrink();

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
                child: Text(
                  'Fans also like',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
              ),
              SizedBox(
                height: 160,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  separatorBuilder: (_, __) => const SizedBox(width: 16),
                  itemCount: similar.length.clamp(0, 12),
                  itemBuilder: (_, i) {
                    final t = similar[i];
                    return GestureDetector(
                      onTap: () => Navigator.of(context).push(MaterialPageRoute(
                        builder: (_) => ArtistScreen(
                          artistName: t.artist,
                          seedThumbnail: t.thumbnailUrl,
                        ),
                      )),
                      child: SizedBox(
                        width: 100,
                        child: Column(
                          children: [
                            ClipOval(
                              child: Image.network(
                                t.thumbnailUrl,
                                width: 90,
                                height: 90,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => Container(
                                  width: 90,
                                  height: 90,
                                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                                  child: const Icon(Icons.person, size: 40),
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              t.artist,
                              maxLines: 2,
                              textAlign: TextAlign.center,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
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
        },
      ),
    );
  }
}
