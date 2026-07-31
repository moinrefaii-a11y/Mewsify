import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/providers.dart';
import '../../data/models/playlist.dart';
import '../../data/models/track.dart';
import '../../services/playlist_transfer_service.dart';
import '../../widgets/track_actions_sheet.dart';
import '../../widgets/track_artwork.dart';

enum _PlaylistSort { manual, title, artist, duration, recent }

enum _PlaylistAction { rename, cover, copy, share, delete }

extension on _PlaylistSort {
  String get label => switch (this) {
        _PlaylistSort.manual => 'Manual',
        _PlaylistSort.title => 'Title',
        _PlaylistSort.artist => 'Artist',
        _PlaylistSort.duration => 'Duration',
        _PlaylistSort.recent => 'Recently added',
      };
}

class PlaylistScreen extends ConsumerStatefulWidget {
  const PlaylistScreen({super.key, required this.playlistId});

  final String playlistId;

  @override
  ConsumerState<PlaylistScreen> createState() => _PlaylistScreenState();
}

class _PlaylistScreenState extends ConsumerState<PlaylistScreen> {
  final TextEditingController _searchController = TextEditingController();
  final Set<String> _pendingRemovalIds = <String>{};
  _PlaylistSort _sort = _PlaylistSort.manual;

  String _entryKey(Track track) =>
      '${track.id}\u0000${track.sourceVideoId}\u0000${track.addedAt.microsecondsSinceEpoch}';

  bool _sameEntry(Track first, Track second) =>
      first.id == second.id &&
      first.sourceVideoId == second.sourceVideoId &&
      first.addedAt == second.addedAt;

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _searchController
      ..removeListener(_onSearchChanged)
      ..dispose();
    super.dispose();
  }

  void _onSearchChanged() => setState(() {});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable:
          Hive.box<Playlist>('playlists').listenable(keys: [widget.playlistId]),
      builder: (_, __, ___) {
        final library = ref.read(libraryProvider);
        final playlist = library.getPlaylist(widget.playlistId);
        if (playlist == null) {
          return const Scaffold(
            body: Center(child: Text('Playlist not found')),
          );
        }

        final tracks = _visibleTracks(playlist);
        final canReorder = _pendingRemovalIds.isEmpty &&
            _sort == _PlaylistSort.manual &&
            _searchController.text.trim().isEmpty;
        final scheme = Theme.of(context).colorScheme;
        return Scaffold(
          body: CustomScrollView(
            slivers: [
              SliverAppBar(
                expandedHeight: 250,
                pinned: true,
                actions: [
                  PopupMenuButton<_PlaylistAction>(
                    tooltip: 'Playlist actions',
                    onSelected: (action) => _handleAction(action, playlist),
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: _PlaylistAction.rename,
                        child: ListTile(
                          leading: Icon(Icons.edit_outlined),
                          title: Text('Rename'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      PopupMenuItem(
                        value: _PlaylistAction.cover,
                        child: ListTile(
                          leading: Icon(Icons.image_outlined),
                          title: Text('Choose cover'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      PopupMenuItem(
                        value: _PlaylistAction.copy,
                        child: ListTile(
                          leading: Icon(Icons.copy_all_outlined),
                          title: Text('Copy playlist JSON'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      PopupMenuItem(
                        value: _PlaylistAction.share,
                        child: ListTile(
                          leading: Icon(Icons.share_outlined),
                          title: Text('Share playlist JSON'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      PopupMenuDivider(),
                      PopupMenuItem(
                        value: _PlaylistAction.delete,
                        child: ListTile(
                          leading: Icon(Icons.delete_outline),
                          title: Text('Delete'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ],
                  ),
                ],
                flexibleSpace: FlexibleSpaceBar(
                  title: Text(
                    playlist.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  titlePadding: const EdgeInsetsDirectional.only(
                    start: 56,
                    bottom: 16,
                    end: 56,
                  ),
                  background: _PlaylistHeader(
                    playlist: playlist,
                    onCoverTap: () => _chooseCover(playlist),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 900),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                    child: Column(
                      children: [
                        TextField(
                          controller: _searchController,
                          textInputAction: TextInputAction.search,
                          decoration: InputDecoration(
                            hintText: 'Search this playlist',
                            prefixIcon: const Icon(Icons.search_rounded),
                            suffixIcon: _searchController.text.isEmpty
                                ? null
                                : IconButton(
                                    tooltip: 'Clear search',
                                    onPressed: _searchController.clear,
                                    icon: const Icon(Icons.close_rounded),
                                  ),
                            filled: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${tracks.length} of ${playlist.tracks.length} ${playlist.tracks.length == 1 ? "track" : "tracks"}',
                                style: TextStyle(
                                  color:
                                      scheme.onSurface.withValues(alpha: .65),
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            DropdownButtonHideUnderline(
                              child: DropdownButton<_PlaylistSort>(
                                value: _sort,
                                borderRadius: BorderRadius.circular(12),
                                icon: const Icon(Icons.sort_rounded),
                                items: [
                                  for (final value in _PlaylistSort.values)
                                    DropdownMenuItem(
                                      value: value,
                                      child: Text(value.label),
                                    ),
                                ],
                                onChanged: (value) {
                                  if (value != null) {
                                    setState(() => _sort = value);
                                  }
                                },
                              ),
                            ),
                          ],
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            IconButton.filledTonal(
                              tooltip: 'Shuffle displayed tracks',
                              icon: const Icon(Icons.shuffle_rounded),
                              onPressed: tracks.isEmpty
                                  ? null
                                  : () {
                                      final shuffled = [...tracks]..shuffle();
                                      ref
                                          .read(audioHandlerProvider)
                                          .setQueue(shuffled);
                                    },
                            ),
                            const SizedBox(width: 10),
                            FilledButton.icon(
                              icon: const Icon(Icons.play_arrow_rounded),
                              label: const Text('Play'),
                              onPressed: tracks.isEmpty
                                  ? null
                                  : () => ref
                                      .read(audioHandlerProvider)
                                      .setQueue(tracks),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (playlist.tracks.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: _PlaylistEmptyState(
                    message:
                        'This playlist is empty.\nAdd songs from any track menu.',
                  ),
                )
              else if (tracks.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: _PlaylistEmptyState(
                    message: 'No tracks match this search.',
                  ),
                )
              else if (canReorder)
                SliverReorderableList(
                  itemCount: tracks.length,
                  onReorderItem: (oldIndex, newIndex) => library
                      .reorderPlaylistTracks(playlist.id, oldIndex, newIndex),
                  itemBuilder: (context, index) => _trackRow(
                    playlist,
                    tracks,
                    index,
                    reorderable: true,
                  ),
                )
              else
                SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, index) => _trackRow(
                      playlist,
                      tracks,
                      index,
                      reorderable: false,
                    ),
                    childCount: tracks.length,
                  ),
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 100)),
            ],
          ),
        );
      },
    );
  }

  List<Track> _visibleTracks(Playlist playlist) {
    final query = _searchController.text.trim().toLowerCase();
    final visible = playlist.tracks.where((track) {
      if (_pendingRemovalIds.contains(_entryKey(track))) return false;
      if (query.isEmpty) return true;
      return track.title.toLowerCase().contains(query) ||
          track.artist.toLowerCase().contains(query) ||
          (track.album?.toLowerCase().contains(query) ?? false);
    }).toList(growable: false);

    final sorted = [...visible];
    switch (_sort) {
      case _PlaylistSort.manual:
        break;
      case _PlaylistSort.title:
        sorted.sort((a, b) => _compareText(a.title, b.title));
      case _PlaylistSort.artist:
        sorted.sort((a, b) {
          final artist = _compareText(a.artist, b.artist);
          return artist != 0 ? artist : _compareText(a.title, b.title);
        });
      case _PlaylistSort.duration:
        sorted.sort((a, b) {
          final duration = a.duration.compareTo(b.duration);
          return duration != 0 ? duration : _compareText(a.title, b.title);
        });
      case _PlaylistSort.recent:
        sorted.sort((a, b) {
          final recent = b.addedAt.compareTo(a.addedAt);
          return recent != 0 ? recent : _compareText(a.title, b.title);
        });
    }
    return List<Track>.unmodifiable(sorted);
  }

  int _compareText(String first, String second) =>
      first.toLowerCase().compareTo(second.toLowerCase());

  Widget _trackRow(
    Playlist playlist,
    List<Track> displayedTracks,
    int index, {
    required bool reorderable,
  }) {
    final track = displayedTracks[index];
    final scheme = Theme.of(context).colorScheme;
    return Dismissible(
      key: ValueKey('${playlist.id}-${_entryKey(track)}'),
      background: Container(
        color: scheme.error.withValues(alpha: .72),
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      direction: _pendingRemovalIds.isEmpty
          ? DismissDirection.endToStart
          : DismissDirection.none,
      onDismissed: (_) async {
        await _removeTrack(playlist, track);
      },
      child: ListTile(
        leading: TrackArtwork(
          url: track.thumbnailUrl,
          width: 48,
          height: 48,
          borderRadius: BorderRadius.circular(7),
        ),
        title: Text(
          track.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          track.artist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _formatDuration(track.duration),
              style: TextStyle(
                color: scheme.onSurface.withValues(alpha: .55),
                fontSize: 12,
              ),
            ),
            if (reorderable) ...[
              const SizedBox(width: 8),
              ReorderableDragStartListener(
                index: index,
                child: const Padding(
                  padding: EdgeInsets.all(8),
                  child: Icon(Icons.drag_handle_rounded),
                ),
              ),
            ],
          ],
        ),
        onTap: () {
          ref
              .read(audioHandlerProvider)
              .setQueue(displayedTracks, startIndex: index);
          ref.read(libraryProvider).recordPlay(track);
        },
        onLongPress: () => TrackActionsSheet.show(context, track),
      ),
    );
  }

  Future<void> _removeTrack(Playlist playlist, Track track) async {
    final entryKey = _entryKey(track);
    if (!mounted || _pendingRemovalIds.contains(entryKey)) return;
    setState(() => _pendingRemovalIds.add(entryKey));

    final originalIndex = playlist.tracks.indexWhere(
      (candidate) => _sameEntry(candidate, track),
    );
    if (originalIndex < 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _pendingRemovalIds.remove(entryKey));
      });
      return;
    }
    final previousTrack =
        originalIndex > 0 ? playlist.tracks[originalIndex - 1] : null;
    final nextTrack = originalIndex + 1 < playlist.tracks.length
        ? playlist.tracks[originalIndex + 1]
        : null;

    try {
      final removed = await ref
          .read(libraryProvider)
          .removeTrackFromPlaylist(playlist.id, track);
      if (!removed) throw StateError('Track was not found in the playlist.');
      if (!mounted) return;
      setState(() => _pendingRemovalIds.remove(entryKey));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Removed “${track.title}”.'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () async {
              await _undoTrackRemoval(
                playlist.id,
                track,
                previousTrack: previousTrack,
                nextTrack: nextTrack,
              );
            },
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _pendingRemovalIds.remove(entryKey));
      _showMessage('Could not remove track. Please try again.');
    }
  }

  Future<void> _undoTrackRemoval(
    String playlistId,
    Track track, {
    required Track? previousTrack,
    required Track? nextTrack,
  }) async {
    try {
      final restored = await ref.read(libraryProvider).restoreTrackToPlaylist(
            playlistId,
            track,
            previousTrack: previousTrack,
            nextTrack: nextTrack,
          );
      if (mounted && !restored) {
        _showMessage(
          'Could not safely restore the track because the playlist changed.',
        );
      }
    } catch (_) {
      if (mounted) _showMessage('Could not restore track. Please try again.');
    }
  }

  String _formatDuration(Duration duration) {
    final minutes = duration.inMinutes;
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Future<void> _handleAction(
    _PlaylistAction action,
    Playlist playlist,
  ) async {
    switch (action) {
      case _PlaylistAction.rename:
        await _editPlaylist(playlist);
      case _PlaylistAction.cover:
        await _chooseCover(playlist);
      case _PlaylistAction.copy:
        await _copyPlaylist(playlist);
      case _PlaylistAction.share:
        await _sharePlaylist(playlist);
      case _PlaylistAction.delete:
        await _deletePlaylist(playlist);
    }
  }

  Future<void> _copyPlaylist(Playlist playlist) async {
    try {
      await const PlaylistTransferService().copyToClipboard(playlist);
      if (mounted) _showMessage('Playlist JSON copied to the clipboard.');
    } catch (error) {
      if (mounted) _showTransferError('Could not copy playlist', error);
    }
  }

  Future<void> _sharePlaylist(Playlist playlist) async {
    try {
      Rect? origin;
      final renderObject = context.findRenderObject();
      if (renderObject is RenderBox && renderObject.hasSize) {
        origin = renderObject.localToGlobal(Offset.zero) & renderObject.size;
      }
      final result = await const PlaylistTransferService().share(
        playlist,
        sharePositionOrigin: origin,
      );
      if (mounted && result.status == ShareResultStatus.success) {
        _showMessage('Playlist shared.');
      }
    } catch (error) {
      if (mounted) _showTransferError('Could not share playlist', error);
    }
  }

  void _showTransferError(String message, Object error) {
    final detail = error is PlaylistTransferException
        ? error.message
        : 'Please try again.';
    _showMessage('$message. $detail');
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _editPlaylist(Playlist playlist) async {
    final controller = TextEditingController(text: playlist.name);
    try {
      final newName = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Rename playlist'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(hintText: 'Playlist name'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, controller.text),
              child: const Text('Save'),
            ),
          ],
        ),
      );
      if (newName != null && newName.trim().isNotEmpty) {
        await ref
            .read(libraryProvider)
            .renamePlaylist(playlist.id, newName.trim());
      }
    } catch (error) {
      if (mounted) _showMessage('Could not rename playlist. Please try again.');
    } finally {
      controller.dispose();
    }
  }

  Future<void> _chooseCover(Playlist playlist) async {
    final artwork = playlist.tracks
        .map((track) => track.thumbnailUrl.trim())
        .where((url) => url.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final selected = await showModalBottomSheet<String?>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: FractionallySizedBox(
          heightFactor: .72,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 12, 12),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Choose playlist cover',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => Navigator.pop(sheetContext, ''),
                      icon: const Icon(Icons.restart_alt_rounded),
                      label: const Text('Reset'),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: artwork.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'No track artwork is available. You can still reset the current cover.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : GridView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                        gridDelegate:
                            const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 180,
                          mainAxisSpacing: 12,
                          crossAxisSpacing: 12,
                        ),
                        itemCount: artwork.length,
                        itemBuilder: (_, index) {
                          final url = artwork[index];
                          final selected = playlist.customCoverUrl == url;
                          return Material(
                            clipBehavior: Clip.antiAlias,
                            borderRadius: BorderRadius.circular(14),
                            color: selected
                                ? Theme.of(context).colorScheme.primaryContainer
                                : Colors.transparent,
                            child: InkWell(
                              onTap: () => Navigator.pop(sheetContext, url),
                              child: Padding(
                                padding: EdgeInsets.all(selected ? 5 : 0),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    TrackArtwork(
                                      url: url,
                                      width: 160,
                                      height: 160,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    if (selected)
                                      const Align(
                                        alignment: Alignment.topRight,
                                        child: Padding(
                                          padding: EdgeInsets.all(8),
                                          child: CircleAvatar(
                                            radius: 14,
                                            child: Icon(
                                              Icons.check_rounded,
                                              size: 18,
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    try {
      await ref
          .read(libraryProvider)
          .setPlaylistCover(playlist.id, selected.isEmpty ? null : selected);
      if (mounted) {
        _showMessage(selected.isEmpty ? 'Cover reset.' : 'Cover updated.');
      }
    } catch (error) {
      if (mounted) _showMessage('Could not update cover. Please try again.');
    }
  }

  Future<void> _deletePlaylist(Playlist playlist) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Delete “${playlist.name}”?'),
        content: const Text(
          'The playlist will be removed, but its tracks remain in your library.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(libraryProvider).deletePlaylist(playlist.id);
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) _showMessage('Could not delete playlist. Please try again.');
    }
  }
}

class _PlaylistEmptyState extends StatelessWidget {
  const _PlaylistEmptyState({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(40),
          child: Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              color:
                  Theme.of(context).colorScheme.onSurface.withValues(alpha: .6),
            ),
          ),
        ),
      );
}

class _PlaylistHeader extends StatelessWidget {
  const _PlaylistHeader({
    required this.playlist,
    required this.onCoverTap,
  });

  final Playlist playlist;
  final VoidCallback onCoverTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                scheme.primary.withValues(alpha: .62),
                scheme.surface,
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 64, bottom: 54),
          child: Center(
            child: Semantics(
              button: true,
              label: 'Choose playlist cover',
              child: InkWell(
                onTap: onCoverTap,
                borderRadius: BorderRadius.circular(18),
                child: Stack(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: playlist.coverUrl == null
                          ? Container(
                              width: 132,
                              height: 132,
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [
                                    scheme.primary,
                                    Color.lerp(
                                      scheme.primary,
                                      Colors.tealAccent,
                                      .5,
                                    )!,
                                  ],
                                ),
                              ),
                              child: const Icon(
                                Icons.queue_music_rounded,
                                color: Colors.white,
                                size: 58,
                              ),
                            )
                          : TrackArtwork(
                              url: playlist.coverUrl!,
                              width: 132,
                              height: 132,
                            ),
                    ),
                    Positioned(
                      right: 7,
                      bottom: 7,
                      child: CircleAvatar(
                        radius: 16,
                        backgroundColor: scheme.surface.withValues(alpha: .9),
                        child: const Icon(Icons.edit_rounded, size: 17),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
