import 'package:audio_service/audio_service.dart';
import 'package:hive/hive.dart';

part 'track.g.dart';

/// A track is the universal unit of playback. Streamed live from YouTube
/// at play time using the InnerTube extractor.
@HiveType(typeId: 0)
class Track {
  @HiveField(0)
  final String id; // Source-prefixed id, e.g. "yt:dQw4w9WgXcQ"
  @HiveField(1)
  final String title;
  @HiveField(2)
  final String artist;
  @HiveField(3)
  final String? album;
  @HiveField(4)
  final String thumbnailUrl;
  @HiveField(5)
  final Duration duration;
  @HiveField(6)
  final String sourceVideoId;
  @HiveField(7)
  final DateTime addedAt;

  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.thumbnailUrl,
    required this.duration,
    required this.sourceVideoId,
    this.album,
    required this.addedAt,
  });

  Track copyWith({
    String? id,
    String? title,
    String? artist,
    String? album,
    String? thumbnailUrl,
    Duration? duration,
    String? sourceVideoId,
    DateTime? addedAt,
  }) =>
      Track(
        id: id ?? this.id,
        title: title ?? this.title,
        artist: artist ?? this.artist,
        album: album ?? this.album,
        thumbnailUrl: thumbnailUrl ?? this.thumbnailUrl,
        duration: duration ?? this.duration,
        sourceVideoId: sourceVideoId ?? this.sourceVideoId,
        addedAt: addedAt ?? this.addedAt,
      );

  /// Return a copy with a resolved [duration]. Used by the audio
  /// handler once just_audio reports the real stream length so the
  /// queue entry (and lock-screen / Bluetooth metadata) is accurate.
  Track copyWithDuration(Duration duration) => Track(
        id: id,
        title: title,
        artist: artist,
        album: album,
        thumbnailUrl: thumbnailUrl,
        duration: duration,
        sourceVideoId: sourceVideoId,
        addedAt: addedAt,
      );

  /// audio_service representation, surfaced on lock screen and notifications.
  MediaItem toMediaItem() => MediaItem(
        id: id,
        title: title,
        artist: artist,
        album: album,
        // `artUri` is nullable; an empty or malformed thumbnail URL would
        // otherwise throw inside audio_service / artwork loading, so parse
        // defensively and fall back to no artwork.
        artUri: _tryParseUri(thumbnailUrl),
        duration: duration,
        extras: {'videoId': sourceVideoId},
      );

  static Uri? _tryParseUri(String raw) {
    if (raw.isEmpty) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme) return null;
    return uri;
  }

  @override
  bool operator ==(Object other) => other is Track && other.id == id;

  @override
  int get hashCode => id.hashCode;
}
