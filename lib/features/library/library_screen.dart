import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../../core/providers.dart';
import '../../data/models/playlist.dart';
import '../../data/models/track.dart';
import '../../services/playlist_transfer_service.dart';
import '../../widgets/liked_songs_tile.dart';
import '../../widgets/track_actions_sheet.dart';
import '../../widgets/track_artwork.dart';
import '../../widgets/track_tile.dart';
import 'playlist_screen.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 3, vsync: this);

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final library = ref.watch(libraryProvider);

    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    'Library',
                    style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                    ),
                  ),
                ),
                FilledButton.tonalIcon(
                  icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                  label: const Text('Smart shuffle'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: () async {
                    HapticFeedback.mediumImpact();
                    await ref.read(audioHandlerProvider).smartShuffle();
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                            content: Text('Started a smart shuffle mix')),
                      );
                    }
                  },
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: LikedSongsTile(),
          ),
          TabBar(
            controller: _tabs,
            tabs: const [
              Tab(text: 'Favorites'),
              Tab(text: 'Playlists'),
              Tab(text: 'History'),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                ValueListenableBuilder(
                  valueListenable: Hive.box<Track>('favorites').listenable(),
                  builder: (_, __, ___) => _trackList(
                    library.favorites,
                    emptyMessage: 'Tap the heart on a track to favorite it.',
                  ),
                ),
                _PlaylistsTab(library: library),
                ValueListenableBuilder(
                  valueListenable: Hive.box<Track>('history').listenable(),
                  builder: (_, __, ___) => _trackList(
                    library.history,
                    emptyMessage: 'Songs you play will show up here.',
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _trackList(List<Track> tracks, {required String emptyMessage}) {
    if (tracks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            emptyMessage,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.5),
            ),
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: tracks.length,
      itemBuilder: (_, i) {
        final t = tracks[i];
        return TrackTile(
          track: t,
          onTap: () {
            ref.read(audioHandlerProvider).playWithAutoplay(t);
            ref.read(libraryProvider).recordPlay(t);
          },
          onLongPress: () => TrackActionsSheet.show(context, t),
          onMore: () => TrackActionsSheet.show(context, t),
        );
      },
    );
  }
}

class _PlaylistsTab extends ConsumerWidget {
  final dynamic library;
  const _PlaylistsTab({required this.library});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ValueListenableBuilder(
      valueListenable: Hive.box<Playlist>('playlists').listenable(),
      builder: (_, __, ___) {
        final playlists = library.playlists as List<Playlist>;
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 520;
                  final create = FilledButton.tonalIcon(
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('New'),
                    onPressed: () => _createPlaylist(context, ref),
                  );
                  final import = OutlinedButton.icon(
                    icon: const Icon(Icons.content_paste_go_rounded),
                    label: const Text('Import from clipboard'),
                    onPressed: () => _importPlaylist(context, ref),
                  );
                  if (compact) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [create, const SizedBox(height: 8), import],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: create),
                      const SizedBox(width: 10),
                      Expanded(child: import),
                    ],
                  );
                },
              ),
            ),
            Expanded(
              child: playlists.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          'No playlists yet. Create one and start adding songs by long-pressing any track.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.5),
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: playlists.length,
                      itemBuilder: (_, i) {
                        final p = playlists[i];
                        return ListTile(
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: p.coverUrl != null
                                ? TrackArtwork(
                                    url: p.coverUrl!,
                                    width: 56,
                                    height: 56,
                                  )
                                : Container(
                                    width: 56,
                                    height: 56,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest,
                                    child:
                                        const Icon(Icons.queue_music_rounded),
                                  ),
                          ),
                          title: Text(
                            p.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            '${p.tracks.length} ${p.tracks.length == 1 ? "track" : "tracks"}',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => PlaylistScreen(playlistId: p.id),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _createPlaylist(BuildContext context, WidgetRef ref) async {
    final controller = TextEditingController();
    try {
      final name = await showDialog<String>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('New playlist'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(hintText: 'Playlist name'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Create'),
            ),
          ],
        ),
      );
      if (name != null && name.trim().isNotEmpty) {
        final playlist = await ref.read(libraryProvider).createPlaylist(name);
        if (context.mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => PlaylistScreen(playlistId: playlist.id),
            ),
          );
        }
      }
    } catch (error) {
      if (context.mounted) {
        _showError(context, 'Could not create playlist', error);
      }
    } finally {
      controller.dispose();
    }
  }

  Future<void> _importPlaylist(BuildContext context, WidgetRef ref) async {
    const transfer = PlaylistTransferService();
    try {
      final decoded = await transfer.decodeFromClipboard();
      if (!context.mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Import playlist?'),
          content: Text(
            '“${decoded.playlistName}”\n'
            '${decoded.tracks.length} tracks'
            '${decoded.skippedCount == 0 ? '' : '\n${decoded.skippedCount} duplicate tracks will be skipped.'}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Import'),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;

      final result = await ref.read(libraryProvider).importPlaylist(
            name: decoded.playlistName,
            tracks: decoded.tracks,
            customCoverUrl: decoded.customCoverUrl,
          );
      if (!context.mounted) return;
      final duplicateCount = decoded.skippedCount + result.duplicateCount;
      final duplicateMessage = duplicateCount == 0
          ? ''
          : ' $duplicateCount duplicate ${duplicateCount == 1 ? 'was' : 'were'} skipped.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Imported ${result.importedTrackCount} tracks.$duplicateMessage',
          ),
        ),
      );
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => PlaylistScreen(playlistId: result.playlist.id),
        ),
      );
    } catch (error) {
      if (context.mounted) {
        _showError(context, 'Could not import playlist', error);
      }
    }
  }

  void _showError(BuildContext context, String message, Object error) {
    final detail = error is PlaylistTransferException
        ? error.message
        : 'Please try again.';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$message. $detail')),
    );
  }
}
