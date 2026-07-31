import 'package:hive/hive.dart';

import 'track.dart';

part 'playlist.g.dart';

/// A user-created playlist. Tracks are stored in the order the user
/// arranged them — the playlists box itself is keyed by [id].
@HiveType(typeId: 1)
class Playlist extends HiveObject {
  @HiveField(0)
  final String id;
  @HiveField(1)
  String name;
  @HiveField(2)
  List<Track> tracks;
  @HiveField(3)
  final DateTime createdAt;
  @HiveField(4)
  String? customCoverUrl;

  Playlist({
    required this.id,
    required this.name,
    required this.tracks,
    required this.createdAt,
    this.customCoverUrl,
  });

  /// A chosen cover takes precedence over the automatic first-track artwork.
  String? get coverUrl {
    final custom = customCoverUrl?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    return tracks.isNotEmpty ? tracks.first.thumbnailUrl : null;
  }
}
