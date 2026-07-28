import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../core/providers.dart';
import '../data/models/track.dart';
import '../features/library/liked_songs_screen.dart';
import 'pressable.dart';

/// Spotify's signature "Liked Songs" gradient shortcut. Two shapes:
///  - [LikedSongsTile] — a full-width row tile (used inside the home
///    quick-access grid), a purple gradient square + "Liked Songs" label.
///  - [LikedSongsCard] — a taller card variant for standalone use.
///
/// Both open [LikedSongsScreen] and live-update their song count from the
/// favorites box.
class LikedSongsTile extends ConsumerWidget {
  const LikedSongsTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder(
      valueListenable: Hive.box<Track>('favorites').listenable(),
      builder: (_, __, ___) {
        final count = ref.read(libraryProvider).favorites.length;
        return Pressable(
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const LikedSongsScreen()),
          ),
          child: Container(
            height: 56,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.antiAlias,
            child: Row(
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        LikedSongsScreen.gradientTop,
                        LikedSongsScreen.gradientBottom,
                      ],
                    ),
                  ),
                  child: const Icon(Icons.favorite_rounded,
                      color: Colors.white, size: 26),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Liked Songs',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                      if (count > 0)
                        Text(
                          '$count ${count == 1 ? "song" : "songs"}',
                          style: TextStyle(
                            fontSize: 12,
                            color:
                                scheme.onSurface.withValues(alpha: 0.6),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
              ],
            ),
          ),
        );
      },
    );
  }
}
