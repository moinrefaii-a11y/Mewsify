import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../data/models/playlist.dart';
import '../data/models/track.dart';
import '../utils/track_identity.dart';

/// A validated playlist decoded from a MewSify transfer payload.
final class DecodedPlaylist {
  const DecodedPlaylist({
    required this.playlistName,
    required this.tracks,
    required this.customCoverUrl,
    required this.skippedCount,
  });

  final String playlistName;
  final List<Track> tracks;
  final String? customCoverUrl;
  final int skippedCount;
}

/// Indicates that playlist transfer data is unsupported or malformed.
final class PlaylistTransferException implements FormatException {
  const PlaylistTransferException(this.message, [this.source, this.offset]);

  @override
  final String message;
  @override
  final dynamic source;
  @override
  final int? offset;

  @override
  String toString() => 'PlaylistTransferException: $message';
}

/// Encodes, validates, shares, and imports portable MewSify playlists.
final class PlaylistTransferService {
  const PlaylistTransferService();

  static const String format = 'mewsify-playlist/v1';
  static const int maxPayloadBytes = 2 * 1024 * 1024;
  static const int maxTrackCount = maxPlaylistTrackCount;
  static const int maxCustomCoverUrlLength = 2048;

  /// Encodes [playlist] as a versioned, validated JSON transfer payload.
  String encode(
    Playlist playlist, {
    String? customCoverUrl,
  }) {
    final name = playlist.name.trim();
    if (name.isEmpty) {
      throw const PlaylistTransferException('Playlist name is required.');
    }
    if (playlist.tracks.length > maxTrackCount) {
      throw const PlaylistTransferException(
        'A playlist cannot contain more than 1000 tracks.',
      );
    }
    final cover = _validatedCustomCoverUrl(
      customCoverUrl ?? playlist.customCoverUrl,
    );

    final payload = jsonEncode({
      'format': format,
      'playlist': {
        'name': name,
        if (cover != null) 'customCoverUrl': cover,
        'tracks': playlist.tracks.map(_trackToJson).toList(growable: false),
      },
    });
    _validatePayloadSize(payload);
    return payload;
  }

  /// Decodes strict v1 JSON and removes canonically equivalent tracks.
  DecodedPlaylist decode(String payload) {
    _validatePayloadSize(payload);
    final dynamic decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException catch (error) {
      throw PlaylistTransferException(
        'Payload is not valid JSON.',
        error.source,
        error.offset,
      );
    }

    final root = _map(decoded, 'Payload');
    if (_requiredString(root, 'format') != format) {
      throw const PlaylistTransferException(
        'Unsupported playlist format. Expected mewsify-playlist/v1.',
      );
    }
    final playlist = _map(root['playlist'], 'playlist');
    final name = _requiredString(playlist, 'name').trim();
    if (name.isEmpty) {
      throw const PlaylistTransferException('Playlist name is required.');
    }
    final cover = _validatedCustomCoverUrl(
      _nullableString(playlist, 'customCoverUrl'),
    );
    final rawTracks = playlist['tracks'];
    if (rawTracks is! List) {
      throw const PlaylistTransferException('tracks must be a JSON array.');
    }
    if (rawTracks.length > maxTrackCount) {
      throw const PlaylistTransferException(
        'A playlist cannot contain more than 1000 tracks.',
      );
    }

    final tracks = <Track>[];
    final identities = TrackIdentityIndex();
    final trackIds = <String>{};
    var skipped = 0;
    for (var index = 0; index < rawTracks.length; index++) {
      final track = _trackFromJson(_map(rawTracks[index], 'tracks[$index]'));
      if (!trackIds.add(track.id)) {
        throw PlaylistTransferException(
          'Track IDs must be unique; duplicate ID at tracks[$index].',
        );
      }
      if (identities.addIfAbsent(track)) {
        tracks.add(track);
      } else {
        skipped++;
      }
    }
    return DecodedPlaylist(
      playlistName: name,
      tracks: List.unmodifiable(tracks),
      customCoverUrl: cover,
      skippedCount: skipped,
    );
  }

  /// Copies an encoded playlist to the system clipboard and returns the JSON.
  Future<String> copyToClipboard(
    Playlist playlist, {
    String? customCoverUrl,
  }) async {
    final payload = encode(playlist, customCoverUrl: customCoverUrl);
    await Clipboard.setData(ClipboardData(text: payload));
    return payload;
  }

  /// Reads and decodes playlist JSON pasted from the system clipboard.
  Future<DecodedPlaylist> decodeFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final payload = data?.text;
    if (payload == null || payload.trim().isEmpty) {
      throw const PlaylistTransferException(
        'The clipboard does not contain playlist JSON.',
      );
    }
    return decode(payload);
  }

  /// Shares an encoded playlist as a temporary `.json` file.
  Future<ShareResult> share(
    Playlist playlist, {
    String? customCoverUrl,
    Rect? sharePositionOrigin,
  }) async {
    final payload = encode(playlist, customCoverUrl: customCoverUrl);
    final directory = await getTemporaryDirectory();
    final fileName = '${_safeFileName(playlist.name)}.mewsify.json';
    final file = File('${directory.path}${Platform.pathSeparator}$fileName');
    await file.writeAsString(payload, encoding: utf8, flush: true);
    try {
      return await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'application/json')],
          fileNameOverrides: [fileName],
          subject: '${playlist.name} — MewSify playlist',
          sharePositionOrigin: sharePositionOrigin,
        ),
      );
    } finally {
      await _deleteBestEffort(file);
    }
  }

  static Map<String, Object?> _trackToJson(Track track) {
    if (track.id.trim().isEmpty ||
        track.title.trim().isEmpty ||
        track.artist.trim().isEmpty ||
        track.sourceVideoId.trim().isEmpty) {
      throw const PlaylistTransferException(
        'Every track requires a non-empty id, title, artist, and sourceVideoId.',
      );
    }
    if (track.duration.isNegative) {
      throw const PlaylistTransferException(
          'Track duration cannot be negative.');
    }
    return {
      'id': track.id,
      'title': track.title,
      'artist': track.artist,
      if (_optionalString(track.album) case final album?) 'album': album,
      'thumbnailUrl': track.thumbnailUrl,
      'durationMs': track.duration.inMilliseconds,
      'sourceVideoId': track.sourceVideoId,
      'addedAt': track.addedAt.toUtc().toIso8601String(),
    };
  }

  static Track _trackFromJson(Map<String, dynamic> json) {
    final id = _requiredString(json, 'id').trim();
    final title = _requiredString(json, 'title').trim();
    final artist = _requiredString(json, 'artist').trim();
    final sourceVideoId = _requiredString(json, 'sourceVideoId').trim();
    if (id.isEmpty ||
        title.isEmpty ||
        artist.isEmpty ||
        sourceVideoId.isEmpty) {
      throw const PlaylistTransferException(
        'Every track requires a non-empty id, title, artist, and sourceVideoId.',
      );
    }
    final durationMs = json['durationMs'];
    if (durationMs is! int || durationMs < 0) {
      throw const PlaylistTransferException(
        'Every track requires a non-negative integer durationMs.',
      );
    }
    final addedAtText = _requiredString(json, 'addedAt');
    final addedAt = DateTime.tryParse(addedAtText);
    if (addedAt == null) {
      throw const PlaylistTransferException(
        'Every track requires a valid addedAt timestamp.',
      );
    }
    return Track(
      id: id,
      title: title,
      artist: artist,
      album: _nullableString(json, 'album'),
      thumbnailUrl: _requiredString(json, 'thumbnailUrl'),
      duration: Duration(milliseconds: durationMs),
      sourceVideoId: sourceVideoId,
      addedAt: addedAt,
    );
  }

  static Map<String, dynamic> _map(dynamic value, String field) {
    if (value is! Map<String, dynamic>) {
      throw PlaylistTransferException('$field must be a JSON object.');
    }
    return value;
  }

  static String _requiredString(Map<String, dynamic> json, String field) {
    if (!json.containsKey(field) || json[field] is! String) {
      throw PlaylistTransferException(
          '$field is required and must be a string.');
    }
    return json[field] as String;
  }

  static String? _nullableString(
    Map<String, dynamic> json,
    String field,
  ) {
    if (!json.containsKey(field) || json[field] == null) return null;
    if (json[field] is! String) {
      throw PlaylistTransferException('$field must be a string when provided.');
    }
    return _optionalString(json[field] as String);
  }

  static String? _validatedCustomCoverUrl(String? value) {
    final cover = _optionalString(value);
    if (cover == null) return null;
    if (cover.length > maxCustomCoverUrlLength) {
      throw const PlaylistTransferException(
        'customCoverUrl cannot exceed 2048 characters.',
      );
    }
    final uri = Uri.tryParse(cover);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.host.isEmpty) {
      throw const PlaylistTransferException(
        'customCoverUrl must be an HTTPS URL.',
      );
    }
    return cover;
  }

  static String? _optionalString(String? value) {
    final normalized = value?.trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }

  static Future<void> _deleteBestEffort(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Temporary exports are cleaned up when possible.
    }
  }

  static void _validatePayloadSize(String payload) {
    if (utf8.encode(payload).length > maxPayloadBytes) {
      throw const PlaylistTransferException(
        'Playlist JSON exceeds the 2 MB limit.',
      );
    }
  }

  static String _safeFileName(String name) {
    final safe = name
        .trim()
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ');
    if (safe.isEmpty) return 'playlist';
    return safe.length <= 80 ? safe : safe.substring(0, 80).trimRight();
  }
}
