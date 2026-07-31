import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;

class LyricsLine {
  const LyricsLine({required this.timestamp, required this.text});

  final Duration timestamp;
  final String text;
}

class LyricsDocument {
  const LyricsDocument({
    required this.lines,
    required this.plainText,
    required this.fetchedAt,
  });

  final List<LyricsLine> lines;
  final String? plainText;
  final DateTime fetchedAt;

  bool get hasSyncedLyrics => lines.isNotEmpty;
  bool get hasPlainLyrics => plainText?.trim().isNotEmpty ?? false;
}

class LyricsException implements Exception {
  const LyricsException(this.message);

  final String message;

  @override
  String toString() => message;
}

class LyricsService {
  LyricsService({http.Client? client, Box<dynamic>? cache})
      : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _cache = cache ?? Hive.box('lyrics_cache');

  static const _endpoint = 'https://lrclib.net/api/get';
  static const _timeout = Duration(seconds: 10);
  static const _successLifetime = Duration(days: 30);
  static const _notFoundLifetime = Duration(days: 1);
  static const _maximumCacheAge = Duration(days: 90);
  static const _maximumCacheEntries = 500;

  final http.Client _client;
  final bool _ownsClient;
  final Box<dynamic> _cache;

  Future<LyricsDocument?> fetch({
    required String artistName,
    required String trackName,
    String? albumName,
    Duration? duration,
    bool forceRefresh = false,
  }) async {
    final artist = _canonicalMetadata(artistName, artist: true);
    final track = _canonicalMetadata(trackName);
    if (artist.isEmpty || track.isEmpty) return null;

    final album = albumName?.trim();
    final usableAlbum = album == null || album.isEmpty ? null : album;
    final usableDuration =
        duration != null && duration > Duration.zero ? duration : null;
    final key = _cacheKey(artist, track, usableAlbum, usableDuration);
    final cached = _readCache(key);
    if (!forceRefresh && cached != null && cached.isFresh) {
      return cached.notFound ? null : cached.document;
    }

    final parameters = <String, String>{
      'artist_name': artist,
      'track_name': track,
      if (usableAlbum != null) 'album_name': usableAlbum,
      if (usableDuration != null)
        'duration': usableDuration.inSeconds.toString(),
    };
    final uri = Uri.parse(_endpoint).replace(queryParameters: parameters);

    try {
      final response = await _client.get(
        uri,
        headers: const {
          'Accept': 'application/json',
          'User-Agent': 'MewSify/0.9.11 lyrics-client',
        },
      ).timeout(_timeout);

      if (response.statusCode == 404) {
        await _writeNotFound(key);
        return null;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw LyricsException(
          'Lyrics service returned HTTP ${response.statusCode}.',
        );
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map) {
        throw const LyricsException('Lyrics service returned invalid data.');
      }
      final payload = Map<String, dynamic>.from(decoded);
      if (!_matchesResponse(
        payload,
        expectedArtist: artist,
        expectedTrack: track,
        expectedDuration: usableDuration,
      )) {
        // LRCLIB can return a loose title match with completely unrelated
        // lyrics. Reject it before parsing/caching instead of showing text
        // from another song or language.
        await _writeNotFound(key);
        return null;
      }
      final synced = payload['syncedLyrics'];
      final plain = payload['plainLyrics'];
      final lines = synced is String ? parseLrc(synced) : const <LyricsLine>[];
      final plainText =
          plain is String && plain.trim().isNotEmpty ? plain.trim() : null;

      if (lines.isEmpty && plainText == null) {
        await _writeNotFound(key);
        return null;
      }

      final document = LyricsDocument(
        lines: lines,
        plainText: plainText,
        fetchedAt: DateTime.now(),
      );
      await _writeDocument(key, document);
      return document;
    } on TimeoutException {
      if (cached?.document != null) return cached!.document;
      throw const LyricsException('Lyrics request timed out. Please retry.');
    } on LyricsException {
      if (cached?.document != null) return cached!.document;
      rethrow;
    } on FormatException {
      if (cached?.document != null) return cached!.document;
      throw const LyricsException('Lyrics service returned invalid data.');
    } catch (_) {
      if (cached?.document != null) return cached!.document;
      throw const LyricsException(
          'Could not load lyrics. Check your connection.');
    }
  }

  static List<LyricsLine> parseLrc(String source) {
    final timestampPattern = RegExp(
      r'\[((?:(?:\d{1,3}):)?\d{1,3}:[0-5]\d(?:[.:]\d{1,3})?)\]',
    );
    final inlineTimestampPattern = RegExp(
      r'<(?:(?:\d{1,3}):)?\d{1,3}:[0-5]\d(?:[.:]\d{1,3})?>',
    );
    final offsetMatch = RegExp(
      r'^\s*\[offset:([+-]?\d+)\]\s*$',
      caseSensitive: false,
      multiLine: true,
    ).firstMatch(source);
    final offsetMilliseconds = int.tryParse(offsetMatch?.group(1) ?? '') ?? 0;
    final parsed = <LyricsLine>[];

    for (final rawLine in const LineSplitter().convert(source)) {
      final matches = timestampPattern.allMatches(rawLine).toList();
      if (matches.isEmpty) continue;
      final text = rawLine
          .replaceAll(timestampPattern, '')
          .replaceAll(inlineTimestampPattern, '')
          .trim();
      if (text.isEmpty) continue;

      for (final match in matches) {
        final timestamp = _parseTimestamp(match.group(1));
        if (timestamp == null) continue;
        final adjusted = timestamp.inMilliseconds + offsetMilliseconds;
        parsed.add(
          LyricsLine(
            timestamp: Duration(milliseconds: adjusted < 0 ? 0 : adjusted),
            text: text,
          ),
        );
      }
    }

    parsed.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    final deduplicated = <LyricsLine>[];
    for (final line in parsed) {
      if (deduplicated.isNotEmpty &&
          deduplicated.last.timestamp == line.timestamp &&
          deduplicated.last.text == line.text) {
        continue;
      }
      deduplicated.add(line);
    }
    return List.unmodifiable(deduplicated);
  }

  static Duration? _parseTimestamp(String? value) {
    if (value == null) return null;
    final match = RegExp(
      r'^(?:(\d{1,3}):)?(\d{1,3}):([0-5]\d)(?:[.:](\d{1,3}))?$',
    ).firstMatch(value);
    if (match == null) return null;

    final hours = int.tryParse(match.group(1) ?? '0');
    final minutes = int.tryParse(match.group(2) ?? '');
    final seconds = int.tryParse(match.group(3) ?? '');
    if (hours == null || minutes == null || seconds == null) return null;
    if (match.group(1) != null && minutes >= 60) return null;

    final fraction = match.group(4) ?? '';
    final milliseconds = fraction.isEmpty
        ? 0
        : int.parse(fraction.padRight(3, '0').substring(0, 3));
    return Duration(
      hours: hours,
      minutes: minutes,
      seconds: seconds,
      milliseconds: milliseconds,
    );
  }

  _CachedLyrics? _readCache(String key) {
    try {
      final raw = _cache.get(key);
      if (raw is! Map) return null;
      final map = Map<String, dynamic>.from(raw);
      final timestamp = map['timestamp'];
      final notFound = map['notFound'] == true;
      if (timestamp is! int) return null;
      final fetchedAt = DateTime.fromMillisecondsSinceEpoch(timestamp);
      final lifetime = notFound ? _notFoundLifetime : _successLifetime;
      final isFresh = DateTime.now().difference(fetchedAt) <= lifetime;
      if (notFound) {
        return _CachedLyrics(
          document: null,
          notFound: true,
          isFresh: isFresh,
        );
      }

      final rawLines = map['lines'];
      final lines = <LyricsLine>[];
      if (rawLines is List) {
        for (final rawLine in rawLines) {
          if (rawLine is! Map) continue;
          final line = Map<String, dynamic>.from(rawLine);
          final milliseconds = line['milliseconds'];
          final text = line['text'];
          if (milliseconds is int && text is String && text.isNotEmpty) {
            lines.add(
              LyricsLine(
                timestamp: Duration(milliseconds: milliseconds),
                text: text,
              ),
            );
          }
        }
      }
      final rawPlain = map['plainText'];
      final plainText =
          rawPlain is String && rawPlain.trim().isNotEmpty ? rawPlain : null;
      if (lines.isEmpty && plainText == null) return null;
      return _CachedLyrics(
        document: LyricsDocument(
          lines: List.unmodifiable(lines),
          plainText: plainText,
          fetchedAt: fetchedAt,
        ),
        notFound: false,
        isFresh: isFresh,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeDocument(String key, LyricsDocument document) async {
    try {
      await _cache.put(key, <String, dynamic>{
        'timestamp': document.fetchedAt.millisecondsSinceEpoch,
        'notFound': false,
        'plainText': document.plainText,
        'lines': document.lines
            .map(
              (line) => <String, dynamic>{
                'milliseconds': line.timestamp.inMilliseconds,
                'text': line.text,
              },
            )
            .toList(growable: false),
      });
      await _pruneCache();
    } catch (_) {
      // Cache maintenance must never turn valid network lyrics into an error.
    }
  }

  Future<void> _writeNotFound(String key) async {
    try {
      await _cache.put(key, <String, dynamic>{
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'notFound': true,
      });
      await _pruneCache();
    } catch (_) {
      // Cache maintenance must never change a valid not-found response.
    }
  }

  Future<void> _pruneCache() async {
    final nowMilliseconds = DateTime.now().millisecondsSinceEpoch;
    final retained = <_CacheEntryAge>[];
    final expiredKeys = <dynamic>[];
    for (final key in _cache.keys.toList(growable: false)) {
      final raw = _cache.get(key);
      if (raw is! Map) {
        expiredKeys.add(key);
        continue;
      }
      final map = Map<dynamic, dynamic>.from(raw);
      final timestamp = map['timestamp'];
      if (timestamp is! int) {
        expiredKeys.add(key);
        continue;
      }
      final lifetime =
          map['notFound'] == true ? _notFoundLifetime : _maximumCacheAge;
      final ageMilliseconds = nowMilliseconds - timestamp;
      if (ageMilliseconds > lifetime.inMilliseconds) {
        expiredKeys.add(key);
      } else {
        retained.add(
          _CacheEntryAge(key: key, writtenAtMilliseconds: timestamp),
        );
      }
    }

    if (expiredKeys.isNotEmpty) await _cache.deleteAll(expiredKeys);
    if (retained.length <= _maximumCacheEntries) return;
    retained.sort(
      (a, b) => b.writtenAtMilliseconds.compareTo(a.writtenAtMilliseconds),
    );
    await _cache.deleteAll(
      retained.skip(_maximumCacheEntries).map((entry) => entry.key),
    );
  }

  static String _canonicalMetadata(String value, {bool artist = false}) {
    var result = value.trim();
    result = result.replaceAll(
      RegExp(r'\s*-\s*Topic\s*$', caseSensitive: false),
      '',
    );
    if (artist) {
      result = result.replaceAll(
        RegExp(r'\s*(?:VEVO|Official)\s*$', caseSensitive: false),
        '',
      );
    } else {
      const noise =
          r'official|lyrics?|video|audio|visuali[sz]er|music video|4k|hd';
      result = result
          .replaceAll(
            RegExp('\\([^)]*(?:$noise)[^)]*\\)', caseSensitive: false),
            ' ',
          )
          .replaceAll(
            RegExp('\\[[^]]*(?:$noise)[^]]*\\]', caseSensitive: false),
            ' ',
          )
          .replaceAll(
            RegExp('\\s*[|•]\\s*(?:$noise).*', caseSensitive: false),
            ' ',
          );
    }
    return result.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _normalizeIdentity(String value) {
    return _canonicalMetadata(value)
        .toLowerCase()
        .replaceAll(
          RegExp(r'''[_\-–—|/\\:;,.!?()\[\]{}"“”'‘’]+'''),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static double _identitySimilarity(String left, String right) {
    final a = _normalizeIdentity(left);
    final b = _normalizeIdentity(right);
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1;
    if (a.contains(b) || b.contains(a)) return 0.92;
    final aTokens = a.split(' ').toSet();
    final bTokens = b.split(' ').toSet();
    final shared = aTokens.intersection(bTokens).length;
    if (shared == 0) return 0;
    final coverage = shared / min(aTokens.length, bTokens.length);
    final union = aTokens.union(bTokens).length;
    final jaccard = union == 0 ? 0.0 : shared / union;
    return max(coverage, jaccard);
  }

  static bool _matchesResponse(
    Map<String, dynamic> payload, {
    required String expectedArtist,
    required String expectedTrack,
    required Duration? expectedDuration,
  }) {
    final returnedTrack = payload['trackName']?.toString().trim() ?? '';
    if (returnedTrack.isEmpty) return false;
    final titleScore = _identitySimilarity(expectedTrack, returnedTrack);
    if (titleScore < 0.62) return false;

    var durationStrong = false;
    final rawDuration = payload['duration'];
    final returnedSeconds = rawDuration is num
        ? rawDuration.toDouble()
        : double.tryParse(rawDuration?.toString() ?? '');
    if (expectedDuration != null && returnedSeconds != null) {
      final expectedSeconds = expectedDuration.inMilliseconds / 1000;
      final tolerance = max(6.0, expectedSeconds * 0.04);
      if ((returnedSeconds - expectedSeconds).abs() > tolerance) return false;
      durationStrong = true;
    }

    final returnedArtist = payload['artistName']?.toString().trim() ?? '';
    if (expectedArtist.isNotEmpty && returnedArtist.isNotEmpty) {
      final artistScore = _identitySimilarity(expectedArtist, returnedArtist);
      if (artistScore < 0.35 && !(titleScore >= 0.9 && durationStrong)) {
        return false;
      }
    }
    return true;
  }

  static String _cacheKey(
    String artist,
    String track,
    String? album,
    Duration? duration,
  ) {
    String normalize(String value) =>
        value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    return <String>[
      'v2',
      normalize(artist),
      normalize(track),
      normalize(album ?? ''),
      duration?.inSeconds.toString() ?? '',
    ].join('|');
  }

  void close() {
    if (_ownsClient) _client.close();
  }
}

class _CacheEntryAge {
  const _CacheEntryAge({
    required this.key,
    required this.writtenAtMilliseconds,
  });

  final dynamic key;
  final int writtenAtMilliseconds;
}

class _CachedLyrics {
  const _CachedLyrics({
    required this.document,
    required this.notFound,
    required this.isFresh,
  });

  final LyricsDocument? document;
  final bool notFound;
  final bool isFresh;
}
