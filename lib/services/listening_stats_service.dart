import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import 'playback_controller.dart';

/// Calendar ranges available in the listening statistics UI.
enum StatisticsPeriod { day, week, month, all }

/// A ranked track in a statistics snapshot.
@immutable
class ListeningTrackStats {
  const ListeningTrackStats({
    required this.id,
    required this.title,
    required this.artist,
    required this.artworkUrl,
    required this.listeningTime,
    required this.plays,
  });

  final String id;
  final String title;
  final String artist;
  final String artworkUrl;
  final Duration listeningTime;
  final int plays;
}

/// A ranked artist in a statistics snapshot.
@immutable
class ListeningArtistStats {
  const ListeningArtistStats({
    required this.name,
    required this.artworkUrl,
    required this.listeningTime,
    required this.plays,
  });

  final String name;
  final String artworkUrl;
  final Duration listeningTime;
  final int plays;
}

/// Immutable aggregate returned to presentation code.
@immutable
class ListeningStatsSnapshot {
  const ListeningStatsSnapshot({
    required this.period,
    required this.listeningTime,
    required this.qualifiedPlays,
    required this.uniqueTracks,
    required this.topTracks,
    required this.topArtists,
    this.rangeStart,
    this.rangeEnd,
  });

  final StatisticsPeriod period;
  final Duration listeningTime;
  final int qualifiedPlays;
  final int uniqueTracks;
  final List<ListeningTrackStats> topTracks;
  final List<ListeningArtistStats> topArtists;
  final DateTime? rangeStart;
  final DateTime? rangeEnd;

  bool get isEmpty => listeningTime == Duration.zero && qualifiedPlays == 0;
}

/// Records playback without controlling or mutating [PlaybackController].
///
/// Time is measured by a monotonic wall-time clock while the handler reports
/// playing. Player positions are deliberately never used for elapsed time, so
/// seeking cannot add or remove listening time.
class ListeningStatsService {
  ListeningStatsService(
    this._audioHandler, {
    this.retainedDailyRecords = 400,
    this.flushInterval = const Duration(seconds: 25),
  }) : _box = _listeningStatsBox() {
    _restore();
    _mediaItemSubscription = _audioHandler.mediaItem.listen(_onMediaItem);
    _playingSubscription = _audioHandler.playingStream
        .listen(_setPlaying, onError: _onStreamError);
    _progressSubscription = _audioHandler.progressStream.listen(
      _onProgress,
      onError: _onStreamError,
    );
    _flushTimer = Timer.periodic(flushInterval, (_) => unawaited(flush()));
  }

  static const String boxName = 'listening_stats';
  static const int _schemaVersion = 1;

  final PlaybackController _audioHandler;
  final Box<dynamic> _box;
  final int retainedDailyRecords;
  final Duration flushInterval;
  final ValueNotifier<int> _revision = ValueNotifier<int>(0);
  final Stopwatch _playingClock = Stopwatch();
  final Map<String, _StatsRecord> _daily = <String, _StatsRecord>{};

  _StatsRecord _all = _StatsRecord();
  MediaItem? _currentItem;
  bool _isPlaying = false;
  bool _sessionQualified = false;
  int _sessionMilliseconds = 0;
  bool _dirty = false;
  bool _storageCompatible = true;
  bool _disposed = false;
  Object? _lastError;
  Future<void> _writes = Future<void>.value();

  late final StreamSubscription<MediaItem?> _mediaItemSubscription;
  late final StreamSubscription<bool> _playingSubscription;
  late final StreamSubscription<ProgressData> _progressSubscription;
  late final Timer _flushTimer;

  /// Changes whenever persisted or in-memory totals change.
  ValueListenable<int> get listenable => _revision;

  /// The last passive stream/storage error, if any.
  Object? get lastError => _lastError;

  static Box<dynamic> _listeningStatsBox() {
    if (!Hive.isBoxOpen(boxName)) {
      throw StateError(
        'Hive box "$boxName" must be opened before ListeningStatsService.',
      );
    }
    return Hive.box<dynamic>(boxName);
  }

  void _restore() {
    try {
      final rawVersion = _box.get('v');
      if (rawVersion != null &&
          (rawVersion is! int || rawVersion != _schemaVersion)) {
        _storageCompatible = false;
        _lastError = StateError(
          'Unsupported listening statistics schema version: $rawVersion',
        );
        return;
      }

      _all = _StatsRecord.fromMap(_asMap(_box.get('a')));
      final rawDays = _asMap(_box.get('d'));
      for (final entry in rawDays.entries) {
        if (entry.key is String) {
          _daily[entry.key as String] =
              _StatsRecord.fromMap(_asMap(entry.value));
        }
      }
      if (_pruneDailyRecords()) unawaited(_persist());
    } catch (error) {
      _storageCompatible = false;
      _lastError = error;
      _all = _StatsRecord();
      _daily.clear();
    }
  }

  void _onMediaItem(MediaItem? item) {
    if (_disposed) return;
    final previousId = _currentItem?.id;
    if (previousId == item?.id) {
      if (item != null) _currentItem = item;
      return;
    }

    _checkpoint();
    if (_dirty) unawaited(_persist());
    _currentItem = item;
    _sessionMilliseconds = 0;
    _sessionQualified = false;
    _playingClock.reset();
    if (_isPlaying && item != null) _playingClock.start();
  }

  void _onProgress(ProgressData progress) {
    // `position` is intentionally ignored. It is never an elapsed-time input.
    _setPlaying(progress.playing);
  }

  void _setPlaying(bool playing) {
    if (_disposed || playing == _isPlaying) return;
    if (!playing) {
      _checkpoint();
      _isPlaying = false;
      _playingClock
        ..stop()
        ..reset();
      unawaited(_persist());
      return;
    }

    _isPlaying = true;
    _playingClock
      ..reset()
      ..start();
  }

  void _onStreamError(Object error, StackTrace stackTrace) {
    _lastError = error;
    _notify();
  }

  void _checkpoint({bool notifyListeners = true}) {
    if (!_isPlaying || !_playingClock.isRunning) return;
    final elapsedMilliseconds = _playingClock.elapsedMilliseconds;
    _playingClock.reset();
    final endedAt = DateTime.now();
    final item = _currentItem;
    if (item == null || elapsedMilliseconds <= 0) return;

    final startedAt = endedAt.subtract(
      Duration(milliseconds: elapsedMilliseconds),
    );
    final before = _sessionMilliseconds;
    _sessionMilliseconds += elapsedMilliseconds;
    _recordTime(item, startedAt, endedAt);

    final threshold = _qualificationThreshold(item);
    if (!_sessionQualified &&
        before < threshold &&
        _sessionMilliseconds >= threshold) {
      _sessionQualified = true;
      final qualificationTime = startedAt.add(
        Duration(milliseconds: threshold - before),
      );
      _all.addPlay(item);
      _daily
          .putIfAbsent(_dayKey(qualificationTime), _StatsRecord.new)
          .addPlay(item);
    }

    _dirty = true;
    _pruneDailyRecords();
    if (notifyListeners) _notify();
  }

  int _qualificationThreshold(MediaItem item) {
    const thirtySeconds = 30000;
    final durationMilliseconds = item.duration?.inMilliseconds ?? 0;
    if (durationMilliseconds <= 0) return thirtySeconds;
    final half = (durationMilliseconds / 2).ceil();
    if (half < 1) return 1;
    return half < thirtySeconds ? half : thirtySeconds;
  }

  void _recordTime(MediaItem item, DateTime startedAt, DateTime endedAt) {
    var cursor = startedAt;
    var recordedMilliseconds = 0;
    while (cursor.isBefore(endedAt)) {
      final nextDay = DateTime(cursor.year, cursor.month, cursor.day + 1);
      final segmentEnd = nextDay.isBefore(endedAt) ? nextDay : endedAt;
      final milliseconds = segmentEnd.difference(cursor).inMilliseconds;
      if (milliseconds > 0) {
        _daily
            .putIfAbsent(_dayKey(cursor), _StatsRecord.new)
            .addTime(item, milliseconds);
        _all.addTime(item, milliseconds);
        recordedMilliseconds += milliseconds;
      }
      cursor = segmentEnd;
    }

    // Date-time precision or a local clock transition must never lose elapsed
    // monotonic time. Attribute any remainder to the day the checkpoint ended.
    final expected = endedAt.difference(startedAt).inMilliseconds;
    final remainder = expected - recordedMilliseconds;
    if (remainder > 0) {
      _daily
          .putIfAbsent(_dayKey(endedAt), _StatsRecord.new)
          .addTime(item, remainder);
      _all.addTime(item, remainder);
    }
  }

  /// Flushes the current elapsed interval and queues a compact Hive write.
  Future<void> flush() async {
    if (_disposed) return;
    _checkpoint();
    await _persist();
  }

  Future<void> _persist() {
    if (!_storageCompatible || !_dirty) return _writes;
    _writes = _writes.then((_) async {
      while (_dirty) {
        _dirty = false;
        final encodedDays = <String, dynamic>{
          for (final entry in _daily.entries) entry.key: entry.value.toMap(),
        };
        await _box.putAll(<dynamic, dynamic>{
          'v': _schemaVersion,
          'a': _all.toMap(),
          'd': encodedDays,
        });
      }
    }).catchError((Object error, StackTrace stackTrace) {
      _lastError = error;
      _dirty = true;
      _notify();
    });
    return _writes;
  }

  bool _pruneDailyRecords() {
    if (_daily.length <= retainedDailyRecords) return false;
    final keys = _daily.keys.toList()..sort();
    final removeCount = keys.length - retainedDailyRecords;
    for (final key in keys.take(removeCount)) {
      _daily.remove(key);
    }
    _dirty = true;
    return true;
  }

  /// Returns a current snapshot. Active playback is projected onto copies of
  /// the records so reading during widget build never notifies or persists.
  ListeningStatsSnapshot snapshot(
    StatisticsPeriod period, {
    int limit = 10,
  }) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    late final DateTime? start;
    switch (period) {
      case StatisticsPeriod.day:
        start = today;
        break;
      case StatisticsPeriod.week:
        start = today.subtract(const Duration(days: 6));
        break;
      case StatisticsPeriod.month:
        start = DateTime(now.year, now.month);
        break;
      case StatisticsPeriod.all:
        start = null;
        break;
    }

    final record = start == null ? _all.copy() : _recordFrom(start, now);
    _projectPendingPlayback(record, rangeStart: start, rangeEnd: now);
    final tracks = _rankTracks(record, limit);
    return ListeningStatsSnapshot(
      period: period,
      listeningTime: Duration(milliseconds: record.milliseconds),
      qualifiedPlays: record.plays,
      uniqueTracks: record.tracks.values
          .where((track) => track.milliseconds > 0 || track.plays > 0)
          .length,
      topTracks: tracks,
      topArtists: _rankArtists(record, limit),
      rangeStart: start,
      rangeEnd: now,
    );
  }

  void _projectPendingPlayback(
    _StatsRecord record, {
    required DateTime? rangeStart,
    required DateTime rangeEnd,
  }) {
    if (_disposed ||
        !_isPlaying ||
        !_playingClock.isRunning ||
        _currentItem == null) {
      return;
    }

    final elapsedMilliseconds = _playingClock.elapsedMilliseconds;
    if (elapsedMilliseconds <= 0) return;
    final item = _currentItem!;
    final intervalStart = rangeEnd.subtract(
      Duration(milliseconds: elapsedMilliseconds),
    );
    final includedStart =
        rangeStart != null && intervalStart.isBefore(rangeStart)
            ? rangeStart
            : intervalStart;
    if (includedStart.isBefore(rangeEnd)) {
      record.addTime(
        item,
        rangeEnd.difference(includedStart).inMilliseconds,
      );
    }

    final threshold = _qualificationThreshold(item);
    final remainingToQualify = threshold - _sessionMilliseconds;
    if (_sessionQualified ||
        remainingToQualify <= 0 ||
        elapsedMilliseconds < remainingToQualify) {
      return;
    }
    final qualifiedAt = intervalStart.add(
      Duration(milliseconds: remainingToQualify),
    );
    if ((rangeStart == null || !qualifiedAt.isBefore(rangeStart)) &&
        !qualifiedAt.isAfter(rangeEnd)) {
      record.addPlay(item);
    }
  }

  /// Returns all four period snapshots keyed by period.
  Map<StatisticsPeriod, ListeningStatsSnapshot> snapshots({int limit = 10}) =>
      <StatisticsPeriod, ListeningStatsSnapshot>{
        for (final period in StatisticsPeriod.values)
          period: snapshot(period, limit: limit),
      };

  List<ListeningTrackStats> topTracks(
    StatisticsPeriod period, {
    int limit = 10,
  }) =>
      snapshot(period, limit: limit).topTracks;

  List<ListeningArtistStats> topArtists(
    StatisticsPeriod period, {
    int limit = 10,
  }) =>
      snapshot(period, limit: limit).topArtists;

  _StatsRecord _recordFrom(DateTime start, DateTime end) {
    final result = _StatsRecord();
    var day = DateTime(start.year, start.month, start.day);
    final finalDay = DateTime(end.year, end.month, end.day);
    while (!day.isAfter(finalDay)) {
      final record = _daily[_dayKey(day)];
      if (record != null) result.addRecord(record);
      day = DateTime(day.year, day.month, day.day + 1);
    }
    return result;
  }

  List<ListeningTrackStats> _rankTracks(_StatsRecord record, int limit) {
    final ranked = record.tracks.entries.toList()
      ..sort((a, b) {
        final time = b.value.milliseconds.compareTo(a.value.milliseconds);
        return time != 0 ? time : b.value.plays.compareTo(a.value.plays);
      });
    return ranked.take(limit).map((entry) {
      final track = entry.value;
      return ListeningTrackStats(
        id: entry.key,
        title: track.title,
        artist: track.artist,
        artworkUrl: track.artworkUrl,
        listeningTime: Duration(milliseconds: track.milliseconds),
        plays: track.plays,
      );
    }).toList(growable: false);
  }

  List<ListeningArtistStats> _rankArtists(_StatsRecord record, int limit) {
    final artists = <String, _ArtistAggregate>{};
    for (final track in record.tracks.values) {
      final name =
          track.artist.trim().isEmpty ? 'Unknown artist' : track.artist;
      artists.putIfAbsent(name, _ArtistAggregate.new).add(track);
    }
    final ranked = artists.entries.toList()
      ..sort((a, b) {
        final time = b.value.milliseconds.compareTo(a.value.milliseconds);
        return time != 0 ? time : b.value.plays.compareTo(a.value.plays);
      });
    return ranked.take(limit).map((entry) {
      final artist = entry.value;
      return ListeningArtistStats(
        name: entry.key,
        artworkUrl: artist.artworkUrl,
        listeningTime: Duration(milliseconds: artist.milliseconds),
        plays: artist.plays,
      );
    }).toList(growable: false);
  }

  /// Deletes local statistics while leaving playback untouched.
  Future<void> clear() async {
    if (_disposed) return;
    _playingClock.reset();
    _all = _StatsRecord();
    _daily.clear();
    _sessionMilliseconds = 0;
    _sessionQualified = false;
    _dirty = false;
    _storageCompatible = true;
    _notify();

    _writes = _writes.then((_) async {
      await _box.clear();
      await _box.put('v', _schemaVersion);
    }).catchError((Object error, StackTrace stackTrace) {
      _lastError = error;
      _notify();
    });
    await _writes;
  }

  /// Stops observation after committing the final active interval.
  Future<void> dispose() async {
    if (_disposed) return;
    _flushTimer.cancel();
    await Future.wait<void>(<Future<void>>[
      _mediaItemSubscription.cancel(),
      _playingSubscription.cancel(),
      _progressSubscription.cancel(),
    ]);
    _checkpoint(notifyListeners: false);
    await _persist();
    _playingClock.stop();
    _disposed = true;
    _revision.dispose();
  }

  void _notify() {
    if (!_disposed) _revision.value++;
  }

  static String _dayKey(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}'
      '${date.month.toString().padLeft(2, '0')}'
      '${date.day.toString().padLeft(2, '0')}';

  static Map<dynamic, dynamic> _asMap(Object? value) {
    if (value is Map) return Map<dynamic, dynamic>.from(value);
    return <dynamic, dynamic>{};
  }
}

class _StatsRecord {
  _StatsRecord({
    this.milliseconds = 0,
    this.plays = 0,
    Map<String, _TrackRecord>? tracks,
  }) : tracks = tracks ?? <String, _TrackRecord>{};

  int milliseconds;
  int plays;
  final Map<String, _TrackRecord> tracks;

  factory _StatsRecord.fromMap(Map<dynamic, dynamic> map) {
    final tracks = <String, _TrackRecord>{};
    final rawTracks = ListeningStatsService._asMap(map['t']);
    for (final entry in rawTracks.entries) {
      if (entry.key is String) {
        tracks[entry.key as String] =
            _TrackRecord.fromMap(ListeningStatsService._asMap(entry.value));
      }
    }
    return _StatsRecord(
      milliseconds: _integer(map['m']),
      plays: _integer(map['p']),
      tracks: tracks,
    );
  }

  _StatsRecord copy() {
    final result = _StatsRecord(milliseconds: milliseconds, plays: plays);
    for (final entry in tracks.entries) {
      result.tracks[entry.key] = entry.value.copy();
    }
    return result;
  }

  void addTime(MediaItem item, int value) {
    milliseconds += value;
    _track(item).milliseconds += value;
  }

  void addPlay(MediaItem item) {
    plays++;
    _track(item).plays++;
  }

  void addRecord(_StatsRecord other) {
    milliseconds += other.milliseconds;
    plays += other.plays;
    for (final entry in other.tracks.entries) {
      tracks.putIfAbsent(entry.key, entry.value.emptyCopy).add(entry.value);
    }
  }

  _TrackRecord _track(MediaItem item) {
    final id = item.id.trim().isNotEmpty
        ? item.id
        : '${item.title}\u0000${item.artist ?? ''}';
    return tracks.putIfAbsent(
      id,
      () => _TrackRecord(
        title: item.title,
        artist: item.artist ?? 'Unknown artist',
        artworkUrl: item.artUri?.toString() ?? '',
      ),
    )..refreshMetadata(item);
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
        'm': milliseconds,
        'p': plays,
        't': <String, dynamic>{
          for (final entry in tracks.entries) entry.key: entry.value.toMap(),
        },
      };
}

class _TrackRecord {
  _TrackRecord({
    required this.title,
    required this.artist,
    required this.artworkUrl,
    this.milliseconds = 0,
    this.plays = 0,
  });

  String title;
  String artist;
  String artworkUrl;
  int milliseconds;
  int plays;

  factory _TrackRecord.fromMap(Map<dynamic, dynamic> map) => _TrackRecord(
        title: map['n'] as String? ?? 'Unknown track',
        artist: map['r'] as String? ?? 'Unknown artist',
        artworkUrl: map['i'] as String? ?? '',
        milliseconds: _integer(map['m']),
        plays: _integer(map['p']),
      );

  _TrackRecord copy() => _TrackRecord(
        title: title,
        artist: artist,
        artworkUrl: artworkUrl,
        milliseconds: milliseconds,
        plays: plays,
      );

  _TrackRecord emptyCopy() => _TrackRecord(
        title: title,
        artist: artist,
        artworkUrl: artworkUrl,
      );

  void add(_TrackRecord other) {
    milliseconds += other.milliseconds;
    plays += other.plays;
    if (title == 'Unknown track' && other.title != 'Unknown track') {
      title = other.title;
    }
    if (artist == 'Unknown artist' && other.artist != 'Unknown artist') {
      artist = other.artist;
    }
    if (artworkUrl.isEmpty) artworkUrl = other.artworkUrl;
  }

  void refreshMetadata(MediaItem item) {
    if (item.title.trim().isNotEmpty) title = item.title;
    final incomingArtist = item.artist?.trim() ?? '';
    if (incomingArtist.isNotEmpty) artist = incomingArtist;
    final incomingArtwork = item.artUri?.toString() ?? '';
    if (incomingArtwork.isNotEmpty) artworkUrl = incomingArtwork;
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
        'n': title,
        'r': artist,
        if (artworkUrl.isNotEmpty) 'i': artworkUrl,
        'm': milliseconds,
        'p': plays,
      };
}

class _ArtistAggregate {
  int milliseconds = 0;
  int plays = 0;
  String artworkUrl = '';
  int _artworkWeight = -1;

  void add(_TrackRecord track) {
    milliseconds += track.milliseconds;
    plays += track.plays;
    if (track.artworkUrl.isNotEmpty && track.milliseconds > _artworkWeight) {
      artworkUrl = track.artworkUrl;
      _artworkWeight = track.milliseconds;
    }
  }
}

int _integer(Object? value) => value is num ? value.toInt() : 0;
