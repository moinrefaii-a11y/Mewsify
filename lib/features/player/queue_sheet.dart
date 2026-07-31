import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../widgets/eq_indicator.dart';
import '../../widgets/track_artwork.dart';

/// Spotify-style queue sheet:
///   • "Now playing" section pinned at the top (not draggable)
///   • "Next in queue" section below, drag-to-reorder + swipe/remove
/// Tapping any row jumps to that track.
class QueueSheet extends ConsumerStatefulWidget {
  const QueueSheet({super.key});

  @override
  ConsumerState<QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends ConsumerState<QueueSheet> {
  bool _sameTrack(Track first, Track second) =>
      first.id == second.id && first.sourceVideoId == second.sourceVideoId;

  int? _validatedSnapshotIndex(
    List<Track> snapshot,
    int snapshotIndex,
    List<Track> latest,
  ) {
    if (snapshotIndex < 0 ||
        snapshotIndex >= snapshot.length ||
        snapshotIndex >= latest.length) {
      return null;
    }
    return _sameTrack(snapshot[snapshotIndex], latest[snapshotIndex])
        ? snapshotIndex
        : null;
  }

  @override
  Widget build(BuildContext context) {
    final handler = ref.read(audioHandlerProvider);
    final tracks = ref.watch(queueProvider).valueOrNull ?? handler.currentQueue;
    final currentTrack = ref.watch(currentTrackProvider).valueOrNull;
    var current = handler.currentIndex;
    if (current < 0 ||
        current >= tracks.length ||
        (currentTrack != null && !_sameTrack(tracks[current], currentTrack))) {
      current = currentTrack == null
          ? -1
          : tracks.indexWhere((track) => _sameTrack(track, currentTrack));
    }
    final scheme = Theme.of(context).colorScheme;

    final upNext = <int>[];
    for (var i = current + 1; i < tracks.length; i++) {
      upNext.add(i);
    }

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      minChildSize: 0.4,
      maxChildSize: 0.96,
      builder: (context, scrollController) {
        return Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.onSurface.withValues(alpha: 0.25),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Queue',
                    style:
                        TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
              ),
            ),
            Expanded(
              child: CustomScrollView(
                controller: scrollController,
                slivers: [
                  // --- Now playing ---
                  if (current >= 0 && current < tracks.length) ...[
                    const _SectionLabel('Now playing'),
                    SliverToBoxAdapter(
                      child: _QueueRow(
                        title: tracks[current].title,
                        artist: tracks[current].artist,
                        thumb: tracks[current].thumbnailUrl,
                        highlight: true,
                        trailing: Consumer(
                          builder: (context, ref, _) {
                            final playing =
                                ref.watch(isPlayingProvider).valueOrNull ??
                                    false;
                            return EqIndicator(
                              size: 22,
                              color: scheme.primary,
                              playing: playing,
                            );
                          },
                        ),
                        onTap: () {},
                      ),
                    ),
                  ],
                  // --- Next in queue (reorderable) ---
                  if (upNext.isNotEmpty) ...[
                    const _SectionLabel('Next in queue'),
                    SliverReorderableList(
                      itemCount: upNext.length,
                      onReorderItem: (oldI, newI) async {
                        if (oldI < 0 || oldI >= upNext.length) return;

                        // Flutter reports insertion slots and can report
                        // itemCount for a drag to the end. Normalize that
                        // slot before mapping the displayed subset back to
                        // the full logical queue.
                        var displayedTo = newI;
                        if (displayedTo > oldI) displayedTo--;
                        displayedTo = displayedTo.clamp(0, upNext.length - 1);
                        if (displayedTo == oldI) return;

                        final movingQueueIndex = upNext[oldI];
                        final targetQueueIndex = upNext[displayedTo];
                        if (movingQueueIndex < 0 ||
                            movingQueueIndex >= tracks.length ||
                            targetQueueIndex < 0 ||
                            targetQueueIndex >= tracks.length) {
                          return;
                        }
                        final latest = handler.currentQueue;
                        final from = _validatedSnapshotIndex(
                          tracks,
                          movingQueueIndex,
                          latest,
                        );
                        final to = _validatedSnapshotIndex(
                          tracks,
                          targetQueueIndex,
                          latest,
                        );
                        if (from == null ||
                            to == null ||
                            from <= handler.currentIndex ||
                            to <= handler.currentIndex) {
                          return;
                        }
                        await handler.moveQueueItem(from, to);
                      },
                      itemBuilder: (context, i) {
                        final qi = upNext[i];
                        final t = tracks[qi];
                        return _QueueRow(
                          key: ValueKey(
                            'q_${t.id}_${t.sourceVideoId}_$qi',
                          ),
                          title: t.title,
                          artist: t.artist,
                          thumb: t.thumbnailUrl,
                          reorderIndex: i,
                          onTap: () {
                            final latestIndex = _validatedSnapshotIndex(
                              tracks,
                              qi,
                              handler.currentQueue,
                            );
                            if (latestIndex == null) return;
                            handler.skipToQueueItem(latestIndex);
                            Navigator.of(context).pop();
                          },
                          onRemove: () async {
                            final latestIndex = _validatedSnapshotIndex(
                              tracks,
                              qi,
                              handler.currentQueue,
                            );
                            if (latestIndex == null ||
                                latestIndex <= handler.currentIndex) {
                              return;
                            }
                            await handler.removeQueueItemAt(latestIndex);
                          },
                        );
                      },
                    ),
                  ],
                  if (upNext.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Center(
                          child: Text(
                            'Nothing up next yet',
                            style: TextStyle(
                              color: scheme.onSurface.withValues(alpha: 0.5),
                            ),
                          ),
                        ),
                      ),
                    ),
                  const SliverToBoxAdapter(child: SizedBox(height: 32)),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
        child: Text(
          text.toUpperCase(),
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.4,
            color:
                Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ),
    );
  }
}

class _QueueRow extends StatelessWidget {
  final String title;
  final String artist;
  final String thumb;
  final bool highlight;
  final Widget? trailing;
  final int? reorderIndex;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  const _QueueRow({
    super.key,
    required this.title,
    required this.artist,
    required this.thumb,
    required this.onTap,
    this.highlight = false,
    this.trailing,
    this.reorderIndex,
    this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Row(
          children: [
            TrackArtwork(
              url: thumb,
              width: 48,
              height: 48,
              borderRadius: BorderRadius.circular(8),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                      color: highlight ? scheme.primary : null,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              ),
            ),
            if (trailing != null) trailing!,
            if (onRemove != null)
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                onPressed: onRemove,
              ),
            if (reorderIndex != null)
              ReorderableDragStartListener(
                index: reorderIndex!,
                child: Icon(
                  Icons.drag_handle_rounded,
                  color: scheme.onSurface.withValues(alpha: 0.4),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
