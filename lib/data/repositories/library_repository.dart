import 'dart:math';

import 'package:hive/hive.dart';

import '../../utils/track_identity.dart';
import '../models/playlist.dart';
import '../models/track.dart';

/// Plain result of atomically importing one local playlist.
final class PlaylistImportResult {
  const PlaylistImportResult({
    required this.playlist,
    required this.importedTrackCount,
    required this.duplicateCount,
  });

  final Playlist playlist;
  final int importedTrackCount;
  final int duplicateCount;
}

/// Persists user library data: favorites, play history, playlists.
class LibraryRepository {
  Box<Track> get _favorites => Hive.box<Track>('favorites');
  Box<Track> get _history => Hive.box<Track>('history');
  Box<Playlist> get _playlists => Hive.box<Playlist>('playlists');

  // --- Favorites --------------------------------------------------------

  List<Track> get favorites => _favorites.values.toList()
    ..sort((a, b) => b.addedAt.compareTo(a.addedAt));

  bool isFavorite(String id) => _favorites.containsKey(id);

  Future<void> toggleFavorite(Track track) async {
    if (_favorites.containsKey(track.id)) {
      await _favorites.delete(track.id);
    } else {
      await _favorites.put(track.id, track.copyWith(addedAt: DateTime.now()));
    }
  }

  // --- History ----------------------------------------------------------

  List<Track> get history =>
      _history.values.toList()..sort((a, b) => b.addedAt.compareTo(a.addedAt));

  Future<void> recordPlay(Track track) async {
    await _history.put(track.id, track.copyWith(addedAt: DateTime.now()));
    // Cap history at 200 entries.
    if (_history.length > 200) {
      final oldest = _history.values.toList()
        ..sort((a, b) => a.addedAt.compareTo(b.addedAt));
      await _history.delete(oldest.first.id);
    }
  }

  Future<void> clearHistory() => _history.clear();

  // --- Playlists --------------------------------------------------------

  List<Playlist> get playlists => _playlists.values.toList()
    ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  Playlist? getPlaylist(String id) => _playlists.get(id);

  Future<Playlist> createPlaylist(String name) async {
    final id = _newPlaylistId();
    final pl = Playlist(
      id: id,
      name: name.trim().isEmpty ? 'New playlist' : name.trim(),
      tracks: [],
      createdAt: DateTime.now(),
    );
    await _playlists.put(id, pl);
    return pl;
  }

  Future<void> renamePlaylist(String id, String name) async {
    final pl = _playlists.get(id);
    if (pl == null) return;
    pl.name = name.trim().isEmpty ? pl.name : name.trim();
    await pl.save();
  }

  Future<void> deletePlaylist(String id) => _playlists.delete(id);

  /// Adds a track unless an equivalent recording already exists.
  Future<bool> addTrackToPlaylist(String id, Track track) async {
    final playlist = _playlists.get(id);
    if (playlist == null || playlist.tracks.length >= maxPlaylistTrackCount) {
      return false;
    }
    final identities = TrackIdentityIndex(tracks: playlist.tracks);
    if (playlist.tracks.any((candidate) => candidate.id == track.id) ||
        !identities.addIfAbsent(track)) {
      return false;
    }

    await _saveTracks(playlist, [...playlist.tracks, track]);
    return true;
  }

  Future<void> setPlaylistCover(String id, String? coverUrl) async {
    final playlist = _playlists.get(id);
    if (playlist == null) return;
    final normalized = _optionalString(coverUrl);
    final isTrackArtwork = normalized != null &&
        playlist.tracks.any(
          (track) => track.thumbnailUrl.trim() == normalized,
        );
    final validated = isTrackArtwork
        ? normalized
        : _validatedCustomCoverUrl(normalized, argumentName: 'coverUrl');
    final previous = playlist.customCoverUrl;
    playlist.customCoverUrl = validated;
    try {
      await playlist.save();
    } catch (_) {
      playlist.customCoverUrl = previous;
      rethrow;
    }
  }

  /// Deduplicates plain transfer data and persists it with one box write.
  Future<PlaylistImportResult> importPlaylist({
    required String name,
    required Iterable<Track> tracks,
    String? customCoverUrl,
  }) async {
    final uniqueTracks = <Track>[];
    final identities = TrackIdentityIndex();
    final trackIds = <String>{};
    var duplicates = 0;
    var inputCount = 0;
    for (final track in tracks) {
      inputCount++;
      if (inputCount > maxPlaylistTrackCount) {
        throw ArgumentError.value(
          inputCount,
          'tracks',
          'A playlist cannot contain more than 1000 tracks.',
        );
      }
      if (trackIds.add(track.id) && identities.addIfAbsent(track)) {
        uniqueTracks.add(track);
      } else {
        duplicates++;
      }
    }

    final id = _newPlaylistId();
    final normalizedName = name.trim();
    final playlist = Playlist(
      id: id,
      name: normalizedName.isEmpty ? 'Imported playlist' : normalizedName,
      tracks: List<Track>.unmodifiable(uniqueTracks),
      createdAt: DateTime.now(),
      customCoverUrl: _validatedCustomCoverUrl(
        customCoverUrl,
        argumentName: 'customCoverUrl',
      ),
    );
    await _playlists.put(id, playlist);
    return PlaylistImportResult(
      playlist: playlist,
      importedTrackCount: uniqueTracks.length,
      duplicateCount: duplicates,
    );
  }

  String _newPlaylistId() {
    String candidate;
    do {
      final timestamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      final entropy = _secureRandom.nextInt(0x100000000).toRadixString(36);
      candidate = 'pl-$timestamp-$entropy';
    } while (_playlists.containsKey(candidate));
    return candidate;
  }

  static final Random _secureRandom = Random.secure();

  Future<bool> removeTrackFromPlaylist(String id, Track track) async {
    final playlist = _playlists.get(id);
    if (playlist == null) return false;
    final index = playlist.tracks.indexWhere(
      (candidate) => _samePlaylistEntry(candidate, track),
    );
    if (index < 0) return false;
    final updated = [...playlist.tracks]..removeAt(index);
    await _saveTracks(playlist, updated);
    return true;
  }

  /// Restores a removed track between its surviving neighbors. If both
  /// neighbors moved apart, restoration is refused rather than guessing and
  /// persisting the track at an incorrect position.
  Future<bool> restoreTrackToPlaylist(
    String id,
    Track track, {
    required Track? previousTrack,
    required Track? nextTrack,
  }) async {
    final playlist = _playlists.get(id);
    if (playlist == null ||
        playlist.tracks.length >= maxPlaylistTrackCount ||
        playlist.tracks.any((candidate) => candidate.id == track.id) ||
        TrackIdentityIndex(tracks: playlist.tracks).containsEquivalent(track)) {
      return false;
    }

    final previousIndex = previousTrack == null
        ? -1
        : playlist.tracks.indexWhere(
            (candidate) => _samePlaylistEntry(candidate, previousTrack),
          );
    final nextIndex = nextTrack == null
        ? -1
        : playlist.tracks.indexWhere(
            (candidate) => _samePlaylistEntry(candidate, nextTrack),
          );

    int insertionIndex;
    if (previousIndex >= 0 && nextIndex >= 0) {
      if (nextIndex != previousIndex + 1) return false;
      insertionIndex = nextIndex;
    } else if (previousIndex >= 0) {
      insertionIndex = previousIndex + 1;
    } else if (nextIndex >= 0) {
      insertionIndex = nextIndex;
    } else if (previousTrack == null && nextTrack == null) {
      insertionIndex = 0;
    } else {
      return false;
    }

    final updated = [...playlist.tracks]..insert(insertionIndex, track);
    await _saveTracks(playlist, updated);
    return true;
  }

  static bool _samePlaylistEntry(Track first, Track second) =>
      first.id == second.id &&
      first.sourceVideoId == second.sourceVideoId &&
      first.addedAt == second.addedAt;

  Future<void> reorderPlaylistTracks(
    String id,
    int oldIndex,
    int newIndex,
  ) async {
    final playlist = _playlists.get(id);
    if (playlist == null) return;
    final tracks = [...playlist.tracks];
    if (oldIndex < 0 || oldIndex >= tracks.length) return;
    // Flutter's reorderable-list callbacks report `newIndex` as if the
    // dragged item were still present in the list. Once we remove it,
    // any destination past the original slot shifts down by one — without
    // this adjustment a downward drag lands one slot short.
    if (newIndex > oldIndex) newIndex -= 1;
    newIndex = newIndex.clamp(0, tracks.length - 1);
    final track = tracks.removeAt(oldIndex);
    tracks.insert(newIndex, track);
    await _saveTracks(playlist, tracks);
  }

  Future<void> _saveTracks(Playlist playlist, List<Track> tracks) async {
    final previous = playlist.tracks;
    playlist.tracks = tracks;
    try {
      await playlist.save();
    } catch (_) {
      playlist.tracks = previous;
      rethrow;
    }
  }

  static String? _validatedCustomCoverUrl(
    String? value, {
    required String argumentName,
  }) {
    final cover = _optionalString(value);
    if (cover == null) return null;
    if (cover.length > 2048) {
      throw ArgumentError.value(
        value,
        argumentName,
        'must not exceed 2048 characters',
      );
    }
    final uri = Uri.tryParse(cover);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.host.isEmpty) {
      throw ArgumentError.value(value, argumentName, 'must be an HTTPS URL');
    }
    return cover;
  }

  static String? _optionalString(String? value) {
    final normalized = value?.trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }
}
