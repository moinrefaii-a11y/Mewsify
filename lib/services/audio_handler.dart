// ignore_for_file: annotate_overrides

import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive/hive.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';

import '../data/models/track.dart';
import '../data/sources/youtube_source.dart';
import 'init_serializer.dart';
import 'playback_controller.dart';

/// Reorders [queue] for shuffle: the current track and everything already
/// played (indices `0..currentIndex`) stay put; only the *upcoming* tracks
/// (after `currentIndex`) are shuffled. This keeps "up next" and crossfade
/// preloading reading the real next track instead of just_audio's opaque
/// internal shuffle order.
///
/// Pure function — no side effects — so it can be unit-tested without a
/// platform AudioPlayer.
List<Track> shuffleUpcoming(List<Track> queue, int currentIndex) {
  final splitAt = (currentIndex + 1).clamp(0, queue.length);
  final head = queue.sublist(0, splitAt);
  final tail = queue.sublist(splitAt)..shuffle();
  return [...head, ...tail];
}

/// Restores the pre-shuffle order when shuffle is turned off. Tracks from
/// [saved] that still exist in [current] come back in their original order;
/// anything added while shuffled (e.g. autoplay) is appended in current
/// order so nothing is lost.
///
/// Pure function — unit-testable.
List<Track> restoreOrder(List<Track> saved, List<Track> current) {
  final liveIds = current.map((t) => t.id).toSet();
  final restored = saved.where((t) => liveIds.contains(t.id)).toList();
  final savedIds = saved.map((t) => t.id).toSet();
  restored.addAll(current.where((t) => !savedIds.contains(t.id)));
  return restored;
}

/// Playback pipeline for MewSify.
///
/// v0.6.0 architecture: **ConcatenatingAudioSource** for auto-advance
/// (matches how Spotify / YouTube Music / Apple Music work). The main
/// AudioPlayer plays a concat source; just_audio handles gapless
/// advancement between tracks in native code. Our Dart layer only
/// listens to `currentIndexStream` to know when to fetch more.
///
/// A secondary AudioPlayer overlays during crossfades to blend the
/// last N seconds of the outgoing track with the first N seconds of
/// the incoming one. When the crossfade completes we sync the main
/// player's position to the overlay and hand playback back — the
/// user hears a seamless transition.
///
/// "AutoMix" mode adds three heuristic transition improvements on top
/// of the raw crossfade:
///   - Adaptive fade *duration* (short songs get shorter fades)
///   - Loudness match (caps incoming volume, pads outgoing) so a
///     jarring-loud next track doesn't slam over a mellow current one
///   - Silent-intro detection (implicit — the concat source already
///     handles gapless if the audio itself starts quietly)
class MelodyAudioHandler extends PlaybackController {
  MelodyAudioHandler(this._yt) {
    ready = _init();
  }

  final YouTubeSource _yt;

  /// Completes when the player and persisted queue are initialized.
  late final Future<void> ready;

  /// Main player. Plays a `ConcatenatingAudioSource` that grows as we
  /// resolve upcoming tracks. just_audio auto-advances between items
  /// natively so we never rely on Dart-side end-of-track detection.
  final AudioPlayer _player = AudioPlayer();

  /// Overlay player used only during crossfades. Lazily created.
  ///
  /// `handleAudioSessionActivation: false` + `handleInterruptions:
  /// false` keep it from grabbing audio focus when it starts — without
  /// that, starting the overlay pauses the main player and you'd hear
  /// only the incoming track from its start instead of a real overlap.
  AudioPlayer? _crossfadeLazy;
  AudioPlayer get _crossfadePlayer => _crossfadeLazy ??= AudioPlayer(
        handleAudioSessionActivation: false,
        handleInterruptions: false,
      );

  /// The backing playlist source for `_player`. We mutate it (`.add`,
  /// `.removeAt`) to grow / shrink the queue at runtime.
  final ConcatenatingAudioSource _concat =
      ConcatenatingAudioSource(children: []);

  /// Logical queue: full list of user-visible tracks. May run ahead of
  /// `_concat.length` because we resolve URLs lazily (URLs from
  /// YouTube expire ≤ 6 h, so pre-resolving the whole queue is wasteful).
  final List<Track> _queue = [];

  /// First logical queue index represented by `_concat[0]`.
  /// `_concat` is a lazily materialized contiguous window into `_queue`.
  int _concatStartIndex = 0;

  /// Index within the full logical queue that's currently playing.
  int _currentIndex = 0;

  // Reactive state surfaced to the UI.
  final BehaviorSubject<bool> shuffleMode = BehaviorSubject.seeded(false);
  final BehaviorSubject<PlaybackRepeat> repeatMode =
      BehaviorSubject.seeded(PlaybackRepeat.off);
  final BehaviorSubject<Duration?> sleepTimer = BehaviorSubject.seeded(null);
  final BehaviorSubject<String?> errorEvents = BehaviorSubject.seeded(null);

  // Subscriptions on the main player.
  StreamSubscription? _eventSub;
  StreamSubscription? _stateSub;
  StreamSubscription? _indexSub;
  StreamSubscription? _durationSub;

  Timer? _sleepTimerTask;
  Timer? _crossfadeWatchdog;
  bool _crossfading = false;

  /// A failed optional overlay transition is attempted only once for the
  /// current queue edge. The main concatenating player remains responsible
  /// for the reliable hard cut; retrying every 250 ms flooded iOS with the
  /// same AVFoundation `Cannot Open` failure.
  String? _failedCrossfadeAttemptKey;

  /// Lazy materialization work keyed by queue generation. Callers share and
  /// await the same future instead of treating an already-running resolve as
  /// complete, which previously made Next silently do nothing.
  final Map<int, Future<void>> _upcomingResolutionTasks = <int, Future<void>>{};

  /// Changes whenever the logical queue is replaced or structurally mutated.
  /// Async source and recommendation work must verify both this value and the
  /// captured track identity before committing a result.
  int _queueGeneration = 0;

  /// Playback failures are recovered per concrete concat child, not by a
  /// global timer. This prevents duplicate/delayed native errors from removing
  /// whichever track happens to be current later.
  final Set<AudioSource> _recoveryAttemptedSources = <AudioSource>{};
  final Map<AudioSource, Object> _activeRecoveryGroups =
      <AudioSource, Object>{};
  int _playbackIntentGeneration = 0;
  Future<void>? _activeRecoveryMutation;
  bool _closing = false;

  bool get _playbackRecoveryActive => _activeRecoveryGroups.isNotEmpty;

  /// Related-track fetches are also shared per generation so transport and
  /// end-of-track callers can await an existing autoplay request.
  final Map<int, Future<void>> _relatedRequestTasks = <int, Future<void>>{};

  bool _sameTrackIdentity(Track left, Track right) =>
      left.id == right.id && left.sourceVideoId == right.sourceVideoId;

  void _markQueueStructureChanged() {
    _queueGeneration++;
    _failedCrossfadeAttemptKey = null;
  }

  String _crossfadeAttemptKey(int toIndex) =>
      '$_queueGeneration:$_currentIndex:$toIndex:'
      '${_queue[toIndex].sourceVideoId}';

  /// Monotonic token for playback-initiation requests. Calls that mutate the
  /// player source use this serializer so shared concat updates cannot overlap.
  final InitSerializer _serializer = InitSerializer();

  /// True while [token] is still the newest playback-initiation request.
  bool _isCurrentRequest(int token) => _serializer.isCurrent(token);

  /// Queue [body] behind any in-flight initiator and run it exclusively.
  /// [body] receives the request token captured at enqueue time; it should
  /// return early when [_isCurrentRequest] is false (a newer request was
  /// enqueued after it) so only the most recent tap commits.
  Future<void> _serializeInit(Future<void> Function(int token) body) =>
      _serializer.run(body);

  Future<void> _init() async {
    _bindPlayerListeners();
    _bindProgress();
    await _player.setAudioSource(
      _concat,
      preload: false,
      initialIndex: 0,
    );
    _restoreQueue();
  }

  // ---------------------------------------------------------------------
  //  Player event wiring
  // ---------------------------------------------------------------------

  void _bindPlayerListeners() {
    _eventSub?.cancel();
    _stateSub?.cancel();
    _indexSub?.cancel();
    _durationSub?.cancel();

    _eventSub = _player.playbackEventStream.listen(
      _broadcastState,
      onError: (Object error, StackTrace stackTrace) {
        debugPrint('[Player] mid-stream error: $error');
        _handlePlaybackError(error, stackTrace);
      },
    );

    // Auto-advance is now driven by just_audio's native playlist logic.
    // The Dart side just needs to know WHICH item is playing so it can:
    //   * update the media item (lock screen / notification)
    //   * pre-resolve upcoming URLs
    //   * fetch related tracks when the queue is near-empty
    _indexSub = _player.currentIndexStream.listen((index) {
      if (index == null) return;
      final previousQueueIndex = _currentIndex;
      _syncNowPlayingFromSource();
      if (_currentIndex != previousQueueIndex) {
        _failedCrossfadeAttemptKey = null;
      }
      _ensureUpcomingResolved();
      _maybeAppendRelated();
      _persistQueue();
      _scheduleCrossfade();
    });

    _stateSub = _player.processingStateStream.listen((state) {
      if (state == ProcessingState.completed) {
        // Reached the end of the concat source — no more items and no
        // more upcoming. Try one last related-tracks fetch.
        _handleFinalCompletion();
      }
    });

    _durationSub = _player.durationStream.listen((d) {
      // Rebroadcast MediaItem with the resolved duration so lockscreen
      // + Bluetooth head units show real track info. Anchor to the
      // ACTUAL current source's tag (by videoId) rather than a possibly
      // stale _currentIndex, so we never re-show the wrong track name.
      if (d == null || d == Duration.zero) return;
      final tag = _player.sequenceState?.currentSource?.tag;
      final String? vid =
          tag is MediaItem ? (tag.extras?['videoId'] as String?) : null;
      final qi = vid != null
          ? _queue.indexWhere((t) => t.sourceVideoId == vid)
          : _currentIndex;
      if (qi < 0 || qi >= _queue.length) return;
      final current = _queue[qi];
      if (current.duration != d) {
        _queue[qi] = current.copyWithDuration(d);
      }
      mediaItem.add(_queue[qi].toMediaItem());
    });
  }

  /// Broadcast the "now playing" metadata from the audio source that
  /// is ACTUALLY playing, not from `_queue[_currentIndex]`.
  ///
  /// Each AudioSource carries its own MediaItem `tag`, so reading the
  /// tag of the current source guarantees the displayed title/artist
  /// always matches the audio you hear — even if the logical-queue
  /// index has drifted from the concat index after a broken-track
  /// removal, reorder, or auto-advance race. This is the fix for the
  /// "playing one song but the player shows a different name" bug.
  void _syncNowPlayingFromSource() {
    final seq = _player.sequenceState;
    final tag = seq?.currentSource?.tag;
    if (tag is MediaItem) {
      mediaItem.add(tag);
      // Re-align the logical index to whatever's really playing so the
      // queue-relative helpers (next / previous / up-next) stay honest.
      final vid = (tag.extras?['videoId'] as String?);
      if (vid != null) {
        final qi = _queue.indexWhere((t) => t.sourceVideoId == vid);
        if (qi >= 0) _currentIndex = qi;
      }
      return;
    }
    // Fallback: no tag available — translate the player's window index.
    final concatIndex = _player.currentIndex;
    if (concatIndex != null) {
      final queueIndex = _concatStartIndex + concatIndex;
      if (queueIndex >= 0 && queueIndex < _queue.length) {
        _currentIndex = queueIndex;
        mediaItem.add(_queue[queueIndex].toMediaItem());
      }
    }
  }

  int? _concatIndexForQueue(int queueIndex) {
    final index = queueIndex - _concatStartIndex;
    return index >= 0 && index < _concat.length ? index : null;
  }

  int? _queueIndexForConcat(int? concatIndex) {
    if (concatIndex == null ||
        concatIndex < 0 ||
        concatIndex >= _concat.length) {
      return null;
    }
    final index = _concatStartIndex + concatIndex;
    return index < _queue.length ? index : null;
  }

  // ---------------------------------------------------------------------
  //  Queue setup
  // ---------------------------------------------------------------------

  Future<void> setQueue(List<Track> tracks, {int startIndex = 0}) {
    _playbackIntentGeneration++;
    return _serializeInit((token) async {
      // Reset any in-progress fade so the new queue doesn't start silently
      // on a main player that was ramped toward 0 (with the overlay still
      // holding the previous "next" track).
      await _cancelActiveCrossfade();
      _markQueueStructureChanged();
      _queue
        ..clear()
        ..addAll(tracks);
      queue.add(_queue.map((t) => t.toMediaItem()).toList());

      if (_queue.isEmpty) {
        _currentIndex = 0;
        _concatStartIndex = 0;
        await _player.stop();
        await _concat.clear();
        mediaItem.add(null);
        await _persistQueue();
        return;
      }

      _currentIndex = startIndex.clamp(0, _queue.length - 1);
      // Show the chosen track in the UI IMMEDIATELY, before the ~1-2 s
      // URL resolution, so the player/mini reflect what was tapped.
      mediaItem.add(_queue[_currentIndex].toMediaItem());
      // A newer tap arrived while we were setting up — abandon this one
      // before touching the shared concat source.
      if (!_isCurrentRequest(token)) return;
      await _rebuildConcat(startAt: _currentIndex, initialResolveCount: 3);
      if (!_isCurrentRequest(token)) return;
      if (_concat.length > 0) await _player.play();
      unawaited(_persistQueue());
    });
  }

  /// Rebuild `_concat` as a contiguous window beginning at
  /// `_queue[startAt]`. The explicit window offset keeps logical queue
  /// indices separate from just_audio source indices.
  Future<void> _rebuildConcat({
    required int startAt,
    int initialResolveCount = 3,
  }) async {
    // A previous queue may still be resolving a source or committing a concat
    // add. Wait for those mutations to settle before clear/rebuild; otherwise
    // tapping a channel video while music is playing can lose the new source.
    final pendingResolutions =
        List<Future<void>>.of(_upcomingResolutionTasks.values);
    if (pendingResolutions.isNotEmpty) {
      await Future.wait(
        pendingResolutions.map(
          (task) => task.catchError((Object _, StackTrace __) {}),
        ),
      );
    }

    final generation = _queueGeneration;
    await _concat.clear();
    if (generation != _queueGeneration) return;
    if (_queue.isEmpty) {
      _concatStartIndex = 0;
      return;
    }

    final safeStart = startAt.clamp(0, _queue.length - 1);
    _concatStartIndex = safeStart;
    final headEnd = min(safeStart + initialResolveCount, _queue.length);
    final tracks = List<Track>.of(_queue.sublist(safeStart, headEnd));
    final sources = await Future.wait(tracks.map(_makeSource));

    if (generation != _queueGeneration ||
        safeStart + tracks.length > _queue.length) {
      return;
    }
    for (var i = 0; i < tracks.length; i++) {
      if (!_sameTrackIdentity(_queue[safeStart + i], tracks[i])) return;
    }

    final failedQueueIndices = <int>[];
    for (var i = 0; i < sources.length; i++) {
      if (generation != _queueGeneration) return;
      final source = sources[i];
      if (source != null) {
        await _concat.add(source);
      } else {
        failedQueueIndices.add(safeStart + i);
      }
    }

    // Descending removal avoids index shifts deleting unrelated tracks.
    if (failedQueueIndices.isNotEmpty) {
      for (final index in failedQueueIndices.reversed) {
        _queue.removeAt(index);
      }
      _markQueueStructureChanged();
      queue.add(_queue.map((t) => t.toMediaItem()).toList());
      unawaited(_persistQueue());
    }

    if (_concat.length == 0) {
      _currentIndex =
          _queue.isEmpty ? 0 : _concatStartIndex.clamp(0, _queue.length - 1);
      if (_queue.isEmpty) mediaItem.add(null);
      errorEvents.add('Could not load any tracks');
      return;
    }

    _currentIndex = _concatStartIndex;
    await _player.seek(Duration.zero, index: 0);
  }

  /// Build an [AudioSource] for a single [Track]. Returns null if the
  /// URL couldn't be resolved (which is common for
  /// geo-blocked / age-restricted / removed videos on YouTube).
  Future<AudioSource?> _makeSource(
    Track track, {
    bool forceRefresh = false,
  }) async {
    try {
      // Both playback backends must use an iOS-decodable AAC/MP4 URL.
      final url = await _yt.resolvePlaybackAudioUrl(
        track.sourceVideoId,
        forceRefresh: forceRefresh,
      );
      return AudioSource.uri(
        Uri.parse(url),
        tag: track.toMediaItem(),
      );
    } catch (e) {
      debugPrint('[AudioHandler] source failed for ${track.title}: $e');
      return null;
    }
  }

  /// Called after every index change. Ensures the concat source has
  /// resolved sources for the next couple of tracks so just_audio's
  /// native auto-advance can jump straight to them.
  Future<void> _ensureUpcomingResolved() {
    if (_queue.isEmpty) return Future<void>.value();
    final generation = _queueGeneration;
    final existing = _upcomingResolutionTasks[generation];
    if (existing != null) return existing;

    late final Future<void> task;
    task = _resolveUpcoming(generation).whenComplete(() {
      if (identical(_upcomingResolutionTasks[generation], task)) {
        _upcomingResolutionTasks.remove(generation);
      }
    });
    _upcomingResolutionTasks[generation] = task;
    return task;
  }

  Future<void> _resolveUpcoming(int generation) async {
    var retryCurrentQueue = false;
    final currentConcatIndex =
        _player.currentIndex ?? (_currentIndex - _concatStartIndex);
    // Keep two materialized sources after the active source.
    while (generation == _queueGeneration &&
        _concat.length < currentConcatIndex + 3) {
      final expectedConcatLength = _concat.length;
      final queueIndex = _concatStartIndex + expectedConcatLength;
      if (queueIndex < 0 || queueIndex >= _queue.length) break;
      final track = _queue[queueIndex];
      final src = await _makeSource(track);

      // URL resolution may finish after a tap, reorder, removal, or related
      // append changed the logical queue. Never commit that stale source.
      if (generation != _queueGeneration ||
          queueIndex >= _queue.length ||
          _concat.length != expectedConcatLength ||
          !_sameTrackIdentity(_queue[queueIndex], track)) {
        return;
      }

      if (src != null) {
        await _concat.add(src);
      } else {
        // Removing at the window tail preserves its contiguous mapping.
        _queue.removeAt(queueIndex);
        _markQueueStructureChanged();
        queue.add(_queue.map((t) => t.toMediaItem()).toList());
        unawaited(_persistQueue());
        retryCurrentQueue = true;
        break;
      }
    }

    if (retryCurrentQueue) await _ensureUpcomingResolved();
  }

  /// If we're within 3 items of the tail of the logical queue, fetch
  /// related tracks and append. This is the "infinite radio" behaviour
  /// Spotify/YMusic use.
  Future<void> _maybeAppendRelated() {
    if (_currentIndex + 3 < _queue.length || _queue.isEmpty) {
      return Future<void>.value();
    }

    final generation = _queueGeneration;
    final existing = _relatedRequestTasks[generation];
    if (existing != null) return existing;
    final seed = _queue.last;

    late final Future<void> task;
    task = _appendRelated(generation, seed).whenComplete(() {
      if (identical(_relatedRequestTasks[generation], task)) {
        _relatedRequestTasks.remove(generation);
      }
    });
    _relatedRequestTasks[generation] = task;
    return task;
  }

  Future<void> _appendRelated(int generation, Track seed) async {
    List<Track> pool = const [];
    try {
      pool = await _yt.related(seed.sourceVideoId, limit: 15);
    } catch (_) {}
    if (pool.isEmpty) {
      try {
        pool = await _yt.search(seed.artist, limit: 15);
      } catch (_) {}
    }

    // Never inspect or append to a changed queue using results fetched for
    // an older generation or a different tail track. A replacement
    // generation may have its own request in flight at the same time.
    if (generation != _queueGeneration ||
        _queue.isEmpty ||
        !_sameTrackIdentity(_queue.last, seed)) {
      return;
    }

    // Build a set of normalized titles already in the queue so we
    // don't re-add the same song from a different channel (VEVO vs
    // Topic vs lyric-video re-uploads).
    final seenTitles = _queue.map((t) => _normTitle(t.title)).toSet();
    final picks = <Track>[];
    for (final t in pool) {
      if (_queue.contains(t)) continue;
      if (!_reasonableDuration(t)) continue;
      if (_titleLooksLong(t.title)) continue;
      final norm = _normTitle(t.title);
      if (norm.isEmpty || seenTitles.contains(norm)) continue;
      seenTitles.add(norm);
      picks.add(t);
      if (picks.length >= 8) break;
    }
    if (picks.isEmpty ||
        generation != _queueGeneration ||
        _queue.isEmpty ||
        !_sameTrackIdentity(_queue.last, seed)) {
      return;
    }
    _queue.addAll(picks);
    _markQueueStructureChanged();
    queue.add(_queue.map((t) => t.toMediaItem()).toList());
    unawaited(_persistQueue());
    // Materialize the newly appended tail as part of this operation so
    // transport/end-of-track callers awaiting recommendations can advance.
    await _ensureUpcomingResolved();
  }

  bool _reasonableDuration(Track t) {
    final s = t.duration.inSeconds;
    if (s == 0) return true; // unknown — rely on the title filter
    return s >= 45 && s <= 10 * 60;
  }

  /// True when a title screams "long-form upload" (mix / hour / album /
  /// live radio) — used to keep those out of autoplay.
  bool _titleLooksLong(String title) {
    final l = title.toLowerCase();
    const blockers = [
      'mix',
      'compilation',
      'full album',
      'nonstop',
      'non stop',
      'jukebox',
      'hour',
      'hours',
      'megamix',
      'mashup',
      'top 100',
      'top 50',
      'playlist',
      'all songs',
      'back to back',
      'full movie',
      'live stream',
      'lofi radio',
      '24/7',
    ];
    for (final b in blockers) {
      if (l.contains(b)) return true;
    }
    return false;
  }

  /// Normalise a track title for de-duplication: lowercase, strip
  /// common YouTube decorations ((Official Video), [Lyrics], feat., a
  /// trailing "| channel", etc.) and punctuation, so the same song from
  /// different channels collapses to the same key.
  String _normTitle(String title) {
    var s = title.toLowerCase();
    s = s.replaceAll(RegExp(r'\(.*?\)'), ' ');
    s = s.replaceAll(RegExp(r'\[.*?\]'), ' ');
    s = s.split('|').first;
    s = s.replaceAll(
        RegExp(
            r'official|video|audio|lyrics?|lyric|hd|4k|full|song|feat\.?|ft\.?|remaster(ed)?'),
        ' ');
    s = s.replaceAll(RegExp(r'[^a-z0-9 ]'), ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  void _handlePlaybackError(Object error, StackTrace stackTrace) {
    if (_closing) return;
    final failure = _capturePlaybackFailure();
    if (failure == null) return;

    // Native players commonly report the same failure more than once. Join the
    // recovery already associated with this exact concat child.
    if (_activeRecoveryGroups.containsKey(failure.source)) return;

    final group = Object();
    _activeRecoveryGroups[failure.source] = group;
    if (_recoveryAttemptedSources.contains(failure.source)) {
      unawaited(_skipAfterVerifiedFailure(failure, group));
      return;
    }

    _recoveryAttemptedSources.add(failure.source);
    errorEvents.add('Playback interrupted — retrying…');
    unawaited(_recoverFailedSource(failure, group));
  }

  _PlaybackFailure? _capturePlaybackFailure() {
    final concatIndex = _player.currentIndex;
    final queueIndex = _queueIndexForConcat(concatIndex);
    if (concatIndex == null || queueIndex == null) return null;
    if (concatIndex >= _concat.children.length || queueIndex >= _queue.length) {
      return null;
    }

    final source = _concat.children[concatIndex];
    if (!identical(_player.sequenceState?.currentSource, source)) return null;
    return _PlaybackFailure(
      source: source,
      track: _queue[queueIndex],
      concatIndex: concatIndex,
      queueIndex: queueIndex,
      queueGeneration: _queueGeneration,
      intentGeneration: _playbackIntentGeneration,
      position: _player.position,
      shouldPlay: _player.playing || playbackState.value.playing,
    );
  }

  bool _failureIsCurrent(_PlaybackFailure failure) {
    if (failure.queueGeneration != _queueGeneration ||
        failure.intentGeneration != _playbackIntentGeneration ||
        failure.queueIndex < 0 ||
        failure.queueIndex >= _queue.length ||
        failure.concatIndex < 0 ||
        failure.concatIndex >= _concat.children.length ||
        !_sameTrackIdentity(_queue[failure.queueIndex], failure.track) ||
        !identical(_concat.children[failure.concatIndex], failure.source) ||
        !identical(_player.sequenceState?.currentSource, failure.source)) {
      return false;
    }
    return _player.currentIndex == failure.concatIndex;
  }

  Future<void> _recoverFailedSource(
    _PlaybackFailure failure,
    Object group,
  ) async {
    try {
      await _cancelActiveCrossfade();
      if (!_failureIsCurrent(failure)) throw const _RecoverySuperseded();

      final replacement = await _makeSource(
        failure.track,
        forceRefresh: true,
      ).timeout(const Duration(seconds: 20));
      if (replacement == null) {
        throw Exception('Fresh source resolution failed');
      }
      if (!_failureIsCurrent(failure)) throw const _RecoverySuperseded();

      // The replacement belongs to the same one-time attempt. If native code
      // reports an error while it is being prepared, the active group absorbs
      // the duplicate and this recovery path performs the verified skip.
      _recoveryAttemptedSources.add(replacement);
      _activeRecoveryGroups[replacement] = group;

      var installed = false;
      await _serializeInit((token) async {
        final mutationDone = Completer<void>();
        final mutationFuture = mutationDone.future;
        _activeRecoveryMutation = mutationFuture;
        try {
          if (!_isCurrentRequest(token) || !_failureIsCurrent(failure)) {
            return;
          }

          // Insert first so the native playlist never has a gap. The failed
          // source shifts right; seek to the fresh child, then remove only the
          // captured failed object.
          await _concat.insert(failure.concatIndex, replacement);
          if (!_isCurrentRequest(token) ||
              failure.queueGeneration != _queueGeneration ||
              failure.intentGeneration != _playbackIntentGeneration) {
            await _removeSourceIfPresent(replacement);
            return;
          }

          await _player.seek(failure.position, index: failure.concatIndex);
          if (!_isCurrentRequest(token) ||
              failure.queueGeneration != _queueGeneration ||
              failure.intentGeneration != _playbackIntentGeneration ||
              !identical(
                _player.sequenceState?.currentSource,
                replacement,
              )) {
            await _removeSourceIfPresent(replacement);
            return;
          }

          await _removeSourceIfPresent(failure.source);
          if (failure.shouldPlay) {
            await _player.play();
          } else {
            await _player.pause();
          }
          installed = true;
        } finally {
          if (!mutationDone.isCompleted) mutationDone.complete();
          if (identical(_activeRecoveryMutation, mutationFuture)) {
            _activeRecoveryMutation = null;
          }
        }
      });

      if (!installed) throw const _RecoverySuperseded();
      await _verifyRecoveredPlayback(failure, replacement);
      debugPrint('[Player] refreshed source resumed: ${failure.track.title}');
    } on _RecoverySuperseded {
      debugPrint('[Player] recovery superseded by a newer playback action');
    } catch (error, stackTrace) {
      debugPrint('[Player] refreshed source failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      if (failure.intentGeneration == _playbackIntentGeneration) {
        final currentFailure = _capturePlaybackFailure();
        if (currentFailure != null &&
            _sameTrackIdentity(currentFailure.track, failure.track)) {
          await _skipBrokenAndAdvance(currentFailure);
        }
      }
    } finally {
      _activeRecoveryGroups.removeWhere(
        (_, activeGroup) => identical(activeGroup, group),
      );
      if (_player.playing) _scheduleCrossfade();
    }
  }

  Future<void> _verifyRecoveredPlayback(
    _PlaybackFailure original,
    AudioSource replacement,
  ) async {
    await _player.playerStateStream
        .firstWhere(
          (state) =>
              state.processingState == ProcessingState.ready &&
              (!original.shouldPlay || state.playing),
        )
        .timeout(const Duration(seconds: 8));
    if (original.intentGeneration != _playbackIntentGeneration ||
        !identical(_player.sequenceState?.currentSource, replacement)) {
      throw const _RecoverySuperseded();
    }
  }

  Future<void> _skipAfterVerifiedFailure(
    _PlaybackFailure failure,
    Object group,
  ) async {
    try {
      await _skipBrokenAndAdvance(failure);
    } finally {
      _activeRecoveryGroups.removeWhere(
        (_, activeGroup) => identical(activeGroup, group),
      );
    }
  }

  Future<void> _removeSourceIfPresent(AudioSource source) async {
    final index =
        _concat.children.indexWhere((child) => identical(child, source));
    if (index >= 0) await _concat.removeAt(index);
  }

  Future<void> _skipBrokenAndAdvance(_PlaybackFailure failure) async {
    await _serializeInit((token) async {
      final mutationDone = Completer<void>();
      final mutationFuture = mutationDone.future;
      _activeRecoveryMutation = mutationFuture;
      try {
        if (!_isCurrentRequest(token) || !_failureIsCurrent(failure)) return;
        errorEvents.add('Couldn’t resume this track — skipping');

        _markQueueStructureChanged();
        try {
          await _concat.removeAt(failure.concatIndex);
          if (failure.queueIndex < _queue.length &&
              _sameTrackIdentity(_queue[failure.queueIndex], failure.track)) {
            _queue.removeAt(failure.queueIndex);
          }
          if (_queue.isEmpty) {
            _currentIndex = 0;
            mediaItem.add(null);
          } else {
            _currentIndex = failure.queueIndex.clamp(0, _queue.length - 1);
          }
          queue.add(_queue.map((t) => t.toMediaItem()).toList());
          unawaited(_persistQueue());
        } catch (error) {
          debugPrint('[Player] failed to remove broken source: $error');
          return;
        }

        if (_concat.length > 0 && failure.shouldPlay) {
          await _player.play();
        }
      } finally {
        if (!mutationDone.isCompleted) mutationDone.complete();
        if (identical(_activeRecoveryMutation, mutationFuture)) {
          _activeRecoveryMutation = null;
        }
      }
    });
  }

  Future<void> _handleFinalCompletion() async {
    if (repeatMode.value == PlaybackRepeat.all && _queue.isNotEmpty) {
      await _rebuildConcat(startAt: 0);
      if (_concat.length > 0) await _player.play();
      return;
    }

    await _maybeAppendRelated();
    await _ensureUpcomingResolved();
    final currentConcatIndex = _player.currentIndex;
    if (currentConcatIndex != null && currentConcatIndex + 1 < _concat.length) {
      await _player.seek(Duration.zero, index: currentConcatIndex + 1);
      await _player.play();
    }
  }

  Future<void> playWithAutoplay(Track seed) {
    _playbackIntentGeneration++;
    return _serializeInit((token) async {
      // A fade may be mid-ramp (main player muted, overlay carrying the
      // old "next" track). Reset both players first, or the new song
      // plays silently on the muted main player.
      await _cancelActiveCrossfade();
      _markQueueStructureChanged();
      _queue
        ..clear()
        ..add(seed);
      _currentIndex = 0;
      queue.add(_queue.map((t) => t.toMediaItem()).toList());
      // Reflect the tapped song in the UI instantly (before the URL
      // resolve), so the player shows the right track immediately rather
      // than the previously-playing one for a couple of seconds.
      mediaItem.add(seed.toMediaItem());
      // Abort if the user has already tapped another track — its own
      // serialized run will own the queue; don't clobber it.
      if (!_isCurrentRequest(token)) return;
      await _rebuildConcat(startAt: 0, initialResolveCount: 1);
      if (!_isCurrentRequest(token)) return;
      if (_concat.length > 0) await _player.play();
      unawaited(_maybeAppendRelated());
    });
  }

  // ---------------------------------------------------------------------
  //  Queue persistence
  // ---------------------------------------------------------------------

  static const _queueBoxName = 'queue';
  Future<void> _persistenceChain = Future<void>.value();

  Future<void> _restoreQueue() async {
    if (!Hive.isBoxOpen(_queueBoxName)) return;
    final box = Hive.box<Track>(_queueBoxName);
    if (box.isEmpty) return;
    final rawSavedIndex = Hive.isBoxOpen('settings')
        ? Hive.box('settings').get('queueIndex', defaultValue: 0)
        : 0;
    final savedIndex = rawSavedIndex is int ? rawSavedIndex : 0;

    _queue
      ..clear()
      ..addAll(box.values);
    _markQueueStructureChanged();
    _currentIndex = savedIndex.clamp(0, _queue.length - 1);
    _concatStartIndex = _currentIndex;
    // Keep the queue in memory so the user CAN resume, but do NOT
    // broadcast the now-playing MediaItem. Broadcasting it made the
    // mini player appear on every app launch even though nothing was
    // playing. The mini player should only show once the user actually
    // starts playback (which sets mediaItem via _playIndex/skip).
    // We intentionally skip both `queue.add(...)` and `mediaItem.add`.
  }

  Future<void> _persistQueue() {
    final tracks = List<Track>.unmodifiable(_queue);
    final index =
        tracks.isEmpty ? 0 : _currentIndex.clamp(0, tracks.length - 1);
    final positionMs = tracks.isEmpty ? 0 : _player.position.inMilliseconds;

    final write = _persistenceChain.then((_) async {
      if (!Hive.isBoxOpen(_queueBoxName)) return;
      final box = Hive.box<Track>(_queueBoxName);
      await box.clear();
      await box.addAll(tracks);
      if (!Hive.isBoxOpen('settings')) return;
      final settings = Hive.box('settings');
      await settings.put('queueIndex', index);
      await settings.put('queuePositionMs', positionMs);
    });
    _persistenceChain = write.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        debugPrint('[AudioHandler] queue persistence failed: $error');
      },
    );
    return write;
  }

  // ---------------------------------------------------------------------
  //  Crossfade (AutoMix-style overlay)
  // ---------------------------------------------------------------------

  /// Every 250 ms while the main player is playing, check whether we
  /// should be running a crossfade to the next item. If yes, fire it
  /// off. The main player still auto-advances on its own timeline
  /// (silently, because we ramp its volume to 0); the overlay player
  /// carries the audible transition.
  /// Abort any in-progress crossfade and put both players back to a clean
  /// baseline: watchdog off, `_crossfading` cleared, the overlay stopped,
  /// and — critically — the MAIN player's volume restored to 1.0. Without
  /// this, starting a brand-new track (setQueue / playWithAutoplay) while a
  /// fade had ramped `_player` toward 0 would play the new song SILENTLY on
  /// the muted main player, while the overlay kept the old "next" track —
  /// which reads as "tapped a new song and nothing happens / wrong song".
  Future<void> _cancelActiveCrossfade() async {
    _crossfading = false;
    _crossfadeWatchdog?.cancel();
    try {
      if (_crossfadeLazy != null) {
        await _crossfadeLazy!.setVolume(0.0);
        await _crossfadeLazy!.stop();
      }
    } catch (_) {}
    try {
      await _player.setVolume(1.0);
    } catch (_) {}
  }

  void _scheduleCrossfade() {
    _crossfadeWatchdog?.cancel();
    _crossfadeWatchdog =
        Timer.periodic(const Duration(milliseconds: 250), (_) async {
      if (_playbackRecoveryActive) return;
      if (_crossfading) return;
      if (!_player.playing) return;
      final dur = _player.duration;
      final pos = _player.position;
      if (dur == null || dur.inMilliseconds < 1000) return;
      final rmMs = (dur - pos).inMilliseconds;
      final seconds = _crossfadeSeconds();
      if (seconds <= 0) return;
      final nextIdx = _currentIndex + 1;
      if (nextIdx >= _queue.length) return;
      final attemptKey = _crossfadeAttemptKey(nextIdx);
      if (_failedCrossfadeAttemptKey == attemptKey) return;

      // Pre-warm the incoming track's platform-compatible stream URL a few
      // seconds BEFORE the fade window opens. iOS must never warm WebM/Opus
      // for AVPlayer.
      final windowMs = seconds * 1000 + 300;
      if (rmMs > windowMs && rmMs <= windowMs + 4000) {
        _yt.prewarmPlaybackAudioUrl(_queue[nextIdx].sourceVideoId);
      }

      // Only run the fade if there's a next item queued and we're
      // within the fade window (with a 300 ms lead so the fade starts
      // just before the natural end).
      if (rmMs > 200 && rmMs <= windowMs) {
        await _startCrossfade(toIndex: nextIdx, durationSeconds: seconds);
      }
    });
  }

  int _crossfadeSeconds() {
    if (!Hive.isBoxOpen('settings')) return 5;
    final box = Hive.box('settings');
    // 5 s default if the user has never touched the slider.
    final rawBase = box.get('crossfadeSeconds');
    final base = rawBase is int ? rawBase.clamp(0, 12) : 5;
    if (base == 0) return 0;
    final rawAuto = box.get('crossfadeAuto', defaultValue: false);
    final auto = rawAuto is bool ? rawAuto : false;
    if (!auto) return base;
    // AutoMix adaptive duration — short songs get shorter fades.
    if (_currentIndex >= 0 && _currentIndex < _queue.length) {
      final d = _queue[_currentIndex].duration.inSeconds;
      if (d > 0) {
        if (d < 90) return 2;
        if (d < 150) return 3;
        if (d < 240) return (base * 0.7).round().clamp(2, base);
      }
    }
    return base;
  }

  bool _loudnessMatchEnabled() {
    if (!Hive.isBoxOpen('settings')) return true;
    final raw =
        Hive.box('settings').get('crossfadeLoudnessMatch', defaultValue: true);
    return raw is bool ? raw : true;
  }

  bool _fadeDebugEnabled() {
    if (!Hive.isBoxOpen('settings')) return false;
    final raw = Hive.box('settings').get('crossfadeDebug', defaultValue: false);
    return raw is bool ? raw : false;
  }

  /// Surface a crossfade lifecycle event. Always logs to the console;
  /// when the user has flipped the "Show fade events" debug switch it
  /// also pushes a snackbar via the same error/event channel the shell
  /// already listens on — so you can *see* whether the fade fired and,
  /// if it bailed, exactly why.
  void _fadeDebug(String msg) {
    debugPrint('[Crossfade] $msg');
    if (_fadeDebugEnabled()) errorEvents.add('Crossfade: $msg');
  }

  /// Runs a two-player crossfade between the current track (fading out
  /// on `_player`) and the next track (fading in on `_crossfadePlayer`).
  /// After the fade we resync the main player's position to the
  /// overlay's and hand playback back to the main pipeline.
  Future<void> _startCrossfade({
    required int toIndex,
    required int durationSeconds,
  }) async {
    if (_playbackRecoveryActive || _crossfading || toIndex >= _queue.length) {
      return;
    }
    _crossfading = true;
    _crossfadeWatchdog?.cancel();

    final nextTrack = _queue[toIndex];
    final attemptKey = _crossfadeAttemptKey(toIndex);
    _fadeDebug('firing → "${nextTrack.title}" (${durationSeconds}s)');

    await _ensureUpcomingResolved();
    if (_playbackRecoveryActive) {
      _crossfading = false;
      return;
    }
    final targetConcatIndex = _concatIndexForQueue(toIndex);
    if (targetConcatIndex == null) {
      _fadeDebug('bail: next track not in concat window yet');
      _crossfading = false;
      _scheduleCrossfade();
      return;
    }

    final overlay = _crossfadePlayer;

    try {
      // Prefer a cached URL. If the next track's stream isn't warm yet,
      // resolving it here can stall past the fade window — warn so the
      // debug overlay makes that visible.
      final resolveStart = DateTime.now();
      final url = await _yt.resolvePlaybackAudioUrl(nextTrack.sourceVideoId);
      final resolveMs = DateTime.now().difference(resolveStart).inMilliseconds;
      if (resolveMs > 400) {
        _fadeDebug(
            'slow URL resolve: ${resolveMs}ms (fade window may be lost)');
      }
      await overlay.setAudioSource(
        AudioSource.uri(Uri.parse(url)),
        preload: true,
      );
      await overlay.setVolume(0.0);
      await overlay.play();
    } catch (e) {
      // The concat player will still perform the reliable hard cut. Suppress
      // this optional overlay for the same queue edge instead of retrying the
      // identical failing AVFoundation source four times per second.
      _fadeDebug('bail: could not preload next track: $e');
      _failedCrossfadeAttemptKey = attemptKey;
      _crossfading = false;
      _scheduleCrossfade();
      return;
    }

    // Loudness match: cap incoming and pad outgoing so a jarring-loud
    // next track doesn't slam over a mellow current one.
    final match = _loudnessMatchEnabled();
    final inPeak = match ? 0.92 : 1.0;
    final outPeak = match ? 1.05 : 1.0;

    final steps = (durationSeconds * 20).clamp(20, 240);
    final stepInterval =
        Duration(milliseconds: durationSeconds * 1000 ~/ steps);

    var aborted = false;
    for (var i = 1; i <= steps; i++) {
      final t = i / steps;
      // Equal-power curve sounds smoother than a linear ramp.
      final outVol = (cos(t * pi / 2) * outPeak).clamp(0.0, 1.0);
      final inVol = (sin(t * pi / 2) * inPeak).clamp(0.0, 1.0);
      try {
        await _player.setVolume(outVol);
        await overlay.setVolume(inVol);
      } catch (_) {}
      await Future.delayed(stepInterval);
      if (!_crossfading) {
        aborted = true;
        break;
      }
    }

    // If stop()/dismiss() interrupted the fade, they already handle
    // teardown (including restoring _player volume). Bail without
    // fighting them for control of the players.
    if (aborted) {
      try {
        await overlay.setVolume(0.0);
        await overlay.pause();
      } catch (_) {}
      return;
    }

    // Hand playback back to the main player. During the fade the main
    // player may have auto-advanced from the outgoing track to the
    // incoming one at position 0 — sync it to where the overlay
    // actually is, then restore volume.
    try {
      final overlayPos = overlay.position;
      if (_player.currentIndex != targetConcatIndex) {
        await _player.seek(overlayPos, index: targetConcatIndex);
      } else {
        await _player.seek(overlayPos);
      }
      await _player.setVolume(1.0);
      await overlay.setVolume(0.0);
      await overlay.pause();
    } catch (e) {
      debugPrint('[Crossfade] handoff failed: $e');
    }

    _fadeDebug('completed → now on "${nextTrack.title}"');
    _crossfading = false;
    _currentIndex = toIndex;
    mediaItem.add(nextTrack.toMediaItem());
    _scheduleCrossfade();
    unawaited(_ensureUpcomingResolved());
    unawaited(_maybeAppendRelated());
  }

  // ---------------------------------------------------------------------
  //  Shuffle / repeat / sleep
  // ---------------------------------------------------------------------

  /// Original (pre-shuffle) queue order, kept so toggling shuffle off
  /// restores the list the user built.
  List<Track>? _preShuffleQueue;

  /// Shuffle by reordering OUR `_queue`, not just_audio's internal
  /// shuffle. The whole pipeline (up-next, crossfade preload, autoplay
  /// append) assumes `_queue` is in play order — driving just_audio's
  /// hidden shuffle order instead left those reading the wrong "next"
  /// track. Here we keep just_audio strictly linear and manage order
  /// ourselves, so what shows in "Up next" is exactly what plays.
  ///
  /// Enabling shuffles only the *upcoming* tracks (everything after the
  /// current one), so playback doesn't jump and history stays intact.
  /// Disabling restores the saved order, keeping the current track
  /// selected. Routed through the init chain because it rebuilds the
  /// shared concat window.
  Future<void> toggleShuffle() {
    _playbackIntentGeneration++;
    final enable = !shuffleMode.value;
    shuffleMode.add(enable);
    return _serializeInit((token) async {
      // We never use just_audio's own shuffle — keep it off.
      await _player.setShuffleModeEnabled(false);
      if (_queue.isEmpty) return;

      final current = currentTrack;
      if (enable) {
        _preShuffleQueue = List.of(_queue);
        final reordered = shuffleUpcoming(_queue, _currentIndex);
        _queue
          ..clear()
          ..addAll(reordered);
      } else {
        final saved = _preShuffleQueue;
        _preShuffleQueue = null;
        if (saved != null) {
          final restored = restoreOrder(saved, _queue);
          _queue
            ..clear()
            ..addAll(restored);
        }
      }

      _markQueueStructureChanged();
      // Re-anchor the current index by identity, then rebuild the window
      // around it and resume from the same position.
      if (current != null) {
        final idx = _queue.indexWhere((t) => t.id == current.id);
        _currentIndex =
            idx >= 0 ? idx : _currentIndex.clamp(0, _queue.length - 1);
      }
      queue.add(_queue.map((t) => t.toMediaItem()).toList());

      if (!_isCurrentRequest(token)) return;
      final wasPlaying = _player.playing;
      final pos = _player.position;
      await _rebuildConcat(startAt: _currentIndex);
      if (!_isCurrentRequest(token)) return;
      try {
        await _player.seek(pos);
      } catch (_) {}
      if (wasPlaying && _concat.length > 0) await _player.play();
      unawaited(_persistQueue());
    });
  }

  Future<void> cycleRepeat() async {
    const modes = PlaybackRepeat.values;
    final next = modes[(repeatMode.value.index + 1) % modes.length];
    repeatMode.add(next);
    // Map to just_audio's built-in loop mode too so single-track
    // repeat works even without our watchdog code path.
    switch (next) {
      case PlaybackRepeat.off:
        await _player.setLoopMode(LoopMode.off);
        break;
      case PlaybackRepeat.all:
        await _player.setLoopMode(LoopMode.all);
        break;
      case PlaybackRepeat.one:
        await _player.setLoopMode(LoopMode.one);
        break;
    }
  }

  Future<void> setSleepTimer(Duration? duration) async {
    _sleepTimerTask?.cancel();
    sleepTimer.add(duration);
    if (duration == null) return;
    _sleepTimerTask = Timer(duration, () {
      unawaited(
        pause().catchError((Object error) {
          if (!_closing) {
            debugPrint('[Player] sleep-timer pause failed: $error');
          }
        }),
      );
      sleepTimer.add(null);
    });
  }

  // ---------------------------------------------------------------------
  //  Handler overrides
  // ---------------------------------------------------------------------

  @override
  Future<void> play() async {
    if (_closing) return;
    await _supersedePlaybackRecovery();
    if (_closing) return;
    await _player.play();
  }

  @override
  Future<void> pause() async {
    if (_closing) return;
    await _supersedePlaybackRecovery();
    if (_closing) return;
    try {
      await _player.pause();
    } on MissingPluginException {
      // Hot restart or handler teardown can unregister just_audio while a
      // pause request is suspended behind a recovery mutation.
      if (!_closing) rethrow;
      return;
    }
    if (!_closing) unawaited(_persistQueue());
  }

  @override
  Future<void> seek(Duration position) async {
    await _supersedePlaybackRecovery();
    await _player.seek(position);
  }

  @override
  Future<void> stop() async {
    await _supersedePlaybackRecovery();
    // Abort any in-progress crossfade and restore the main player's volume;
    // otherwise stopping mid-fade (while `_player` is ramped toward 0) leaves
    // it permanently muted on the next play().
    _crossfading = false;
    _crossfadeWatchdog?.cancel();
    await _player.stop();
    try {
      await _player.setVolume(1.0);
    } catch (_) {}
    if (_crossfadeLazy != null) await _crossfadeLazy!.stop();
    await super.stop();
  }

  /// Stop playback when the user swipes the app off the recents view.
  @override
  Future<void> onTaskRemoved() async {
    await stop();
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
  }

  /// Fully dismiss playback — stop, clear the queue, and clear the
  /// now-playing item so the mini player disappears. Called when the
  /// user swipes the mini player away.
  Future<void> dismiss() async {
    await _supersedePlaybackRecovery();
    _crossfading = false;
    _crossfadeWatchdog?.cancel();
    try {
      await _player.stop();
      // Restore volume in case a crossfade was mid-ramp when dismissed.
      await _player.setVolume(1.0);
      if (_crossfadeLazy != null) await _crossfadeLazy!.stop();
    } catch (_) {}
    _markQueueStructureChanged();
    _queue.clear();
    _currentIndex = 0;
    _concatStartIndex = 0;
    try {
      await _concat.clear();
    } catch (_) {}
    queue.add(const []);
    mediaItem.add(null);
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    await _persistQueue();
  }

  bool _isSkipping = false;

  Future<void> _supersedePlaybackRecovery() async {
    _playbackIntentGeneration++;
    final mutation = _activeRecoveryMutation;
    if (mutation != null) {
      try {
        await mutation;
      } catch (_) {}
    }
  }

  @override
  Future<void> skipToNext() async {
    if (_isSkipping) return;
    _isSkipping = true;
    await _supersedePlaybackRecovery();
    await _cancelActiveCrossfade();
    try {
      var currentConcatIndex = _player.currentIndex;
      if (currentConcatIndex != null &&
          currentConcatIndex + 1 < _concat.length) {
        await _jumpNext();
        return;
      }

      await _ensureUpcomingResolved();
      if (_currentIndex + 1 >= _queue.length) {
        await _maybeAppendRelated();
        await _ensureUpcomingResolved();
      }
      currentConcatIndex = _player.currentIndex;
      if (currentConcatIndex != null &&
          currentConcatIndex + 1 < _concat.length) {
        await _jumpNext();
      }
    } finally {
      _isSkipping = false;
    }
  }

  Future<void> _jumpNext() async {
    final wasPlaying = _player.playing;
    await _player.seekToNext();
    if (wasPlaying && !_player.playing) {
      await _player.play();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    await _supersedePlaybackRecovery();
    await _cancelActiveCrossfade();
    if (_player.position > const Duration(seconds: 3)) {
      await _player.seek(Duration.zero);
      return;
    }

    final concatIndex = _player.currentIndex;
    if (concatIndex != null && concatIndex > 0) {
      await _player.seekToPrevious();
      return;
    }
    if (_currentIndex <= 0) return;

    final wasPlaying = _player.playing;
    await _rebuildConcat(startAt: _currentIndex - 1);
    if (wasPlaying && _concat.length > 0) await _player.play();
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= _queue.length) return;
    await _supersedePlaybackRecovery();
    await _cancelActiveCrossfade();
    mediaItem.add(_queue[index].toMediaItem());

    final concatIndex = _concatIndexForQueue(index);
    if (concatIndex != null) {
      await _player.seek(Duration.zero, index: concatIndex);
    } else {
      await _rebuildConcat(startAt: index);
    }
    if (_concat.length > 0) await _player.play();
  }

  @override
  Future<void> addQueueItem(MediaItem mediaItem) async {
    final track = _trackFromMediaItem(mediaItem);
    _queue.add(track);
    _markQueueStructureChanged();
    queue.add(_queue.map((t) => t.toMediaItem()).toList());
    unawaited(_persistQueue());
    unawaited(_ensureUpcomingResolved());
  }

  Future<void> playNext(Track track) async {
    final insertAt = (_currentIndex + 1).clamp(0, _queue.length);
    _queue.insert(insertAt, track);
    _markQueueStructureChanged();
    final generation = _queueGeneration;
    queue.add(_queue.map((t) => t.toMediaItem()).toList());
    unawaited(_persistQueue());

    final concatInsertIndex = insertAt - _concatStartIndex;
    if (concatInsertIndex >= 0 && concatInsertIndex <= _concat.length) {
      final src = await _makeSource(track);
      if (generation != _queueGeneration ||
          insertAt >= _queue.length ||
          !_sameTrackIdentity(_queue[insertAt], track)) {
        unawaited(_ensureUpcomingResolved());
        return;
      }
      if (src != null) {
        await _concat.insert(concatInsertIndex, src);
      } else {
        _queue.removeAt(insertAt);
        _markQueueStructureChanged();
        queue.add(_queue.map((t) => t.toMediaItem()).toList());
        unawaited(_persistQueue());
        errorEvents.add('Could not add unavailable track');
      }
    } else {
      unawaited(_ensureUpcomingResolved());
    }
  }

  Future<void> startRadio(Track seed) async {
    await playWithAutoplay(seed);
  }

  /// Spotify-style Smart Shuffle: interleave the user's library with
  /// fresh related-track recommendations.
  Future<void> smartShuffle() async {
    final libRepo = Hive.isBoxOpen('favorites')
        ? Hive.box<Track>('favorites').values.toList()
        : <Track>[];
    final history = Hive.isBoxOpen('history')
        ? Hive.box<Track>('history').values.toList()
        : <Track>[];
    final library = <Track>{...libRepo, ...history}.toList()..shuffle();
    if (library.isEmpty) return;
    final seed = library.first;
    final generation = _queueGeneration;

    final related = <Track>[];
    try {
      final fresh = await _yt.related(seed.sourceVideoId, limit: 30);
      related.addAll(fresh);
    } catch (_) {}

    // Interleave library picks with related tracks. Walk both lists in
    // lockstep and append whatever remains once the shorter runs out, so
    // no elements are dropped when the two differ greatly in length.
    final mix = <Track>[];
    final lib = library.take(20).toList();
    final maxLen = max(lib.length, related.length);
    for (var i = 0; i < maxLen; i++) {
      if (i < lib.length) mix.add(lib[i]);
      if (i < related.length) mix.add(related[i]);
    }
    final unique = mix.toSet().toList();
    if (unique.isEmpty || generation != _queueGeneration) return;

    shuffleMode.add(true);
    await setQueue(unique);
  }

  @override
  Future<void> removeQueueItemAt(int index) async {
    if (index < 0 || index >= _queue.length) return;

    final concatIndex = _concatIndexForQueue(index);
    _queue.removeAt(index);
    _markQueueStructureChanged();
    if (concatIndex != null) {
      await _concat.removeAt(concatIndex);
    } else if (index < _concatStartIndex) {
      _concatStartIndex--;
    }

    if (_queue.isEmpty) {
      _currentIndex = 0;
      _concatStartIndex = 0;
      mediaItem.add(null);
    } else if (index < _currentIndex) {
      _currentIndex--;
    } else if (_currentIndex >= _queue.length) {
      _currentIndex = _queue.length - 1;
    }
    queue.add(_queue.map((t) => t.toMediaItem()).toList());
    unawaited(_persistQueue());
  }

  /// Reorder a queue item while preserving the materialized window.
  Future<void> moveQueueItem(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= _queue.length) return;
    if (newIndex < 0 || newIndex >= _queue.length) return;
    if (oldIndex == newIndex) return;

    final oldConcatIndex = _concatIndexForQueue(oldIndex);
    final newConcatIndex = _concatIndexForQueue(newIndex);
    final playingTrack = currentTrack;
    final currentPosition = _player.position;
    final wasPlaying = _player.playing;

    final track = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, track);
    _markQueueStructureChanged();

    if (oldIndex == _currentIndex) {
      _currentIndex = newIndex;
    } else if (oldIndex < _currentIndex && newIndex >= _currentIndex) {
      _currentIndex--;
    } else if (oldIndex > _currentIndex && newIndex <= _currentIndex) {
      _currentIndex++;
    }

    if (oldConcatIndex != null && newConcatIndex != null) {
      await _concat.move(oldConcatIndex, newConcatIndex);
    } else {
      final sameUnmaterializedSide = oldConcatIndex == null &&
          newConcatIndex == null &&
          ((oldIndex < _concatStartIndex && newIndex < _concatStartIndex) ||
              (oldIndex >= _concatStartIndex + _concat.length &&
                  newIndex >= _concatStartIndex + _concat.length));
      if (!sameUnmaterializedSide && playingTrack != null) {
        final restoredIndex = _queue.indexOf(playingTrack);
        await _rebuildConcat(startAt: restoredIndex);
        await _player.seek(currentPosition);
        if (wasPlaying && _concat.length > 0) await _player.play();
      }
    }

    queue.add(_queue.map((t) => t.toMediaItem()).toList());
    unawaited(_persistQueue());
  }

  // ---------------------------------------------------------------------
  //  Pre-warm hoist (browser → native audio background handoff)
  // ---------------------------------------------------------------------

  Track? _warmedTrack;
  String? _warmedUrl;
  int _warmRequest = 0;

  /// Resolve and cache only. Player, queue, media state, position, volume,
  /// and history remain untouched until [resumeWarmedHoist].
  Future<bool> prepareForBackgroundHoist(Track track) async {
    final request = ++_warmRequest;
    if (_warmedTrack?.sourceVideoId == track.sourceVideoId &&
        _warmedUrl != null) {
      _warmedTrack = track;
      return true;
    }

    try {
      final url = await _yt.resolvePlaybackAudioUrl(track.sourceVideoId);
      if (request != _warmRequest) return false;
      _warmedTrack = track;
      _warmedUrl = url;
      return true;
    } catch (e) {
      debugPrint('[Hoist] warm failed: $e');
      if (request == _warmRequest) {
        _warmedTrack = null;
        _warmedUrl = null;
      }
      return false;
    }
  }

  /// Commit the latest warmed track under the same serializer as every other
  /// playback initiator. Returns true only after native playback is observed.
  Future<bool> resumeWarmedHoist({
    required String videoId,
    required Duration startAt,
  }) async {
    final track = _warmedTrack;
    final url = _warmedUrl;
    final warmRequest = _warmRequest;
    if (track == null || url == null || track.sourceVideoId != videoId) {
      return false;
    }

    _playbackIntentGeneration++;
    var started = false;
    try {
      await _serializeInit((token) async {
        if (!_isCurrentRequest(token) ||
            warmRequest != _warmRequest ||
            _warmedTrack?.sourceVideoId != track.sourceVideoId ||
            _warmedUrl != url) {
          return;
        }
        if (_player.playing &&
            currentTrack?.sourceVideoId != track.sourceVideoId) {
          return;
        }

        await _cancelActiveCrossfade();
        if (!_isCurrentRequest(token) || warmRequest != _warmRequest) return;

        final source = AudioSource.uri(
          Uri.parse(url),
          tag: track.toMediaItem(),
        );
        _markQueueStructureChanged();
        _queue
          ..clear()
          ..add(track);
        _currentIndex = 0;
        _concatStartIndex = 0;
        queue.add(_queue.map((t) => t.toMediaItem()).toList());
        mediaItem.add(track.toMediaItem());
        await _concat.clear();
        if (!_isCurrentRequest(token) || warmRequest != _warmRequest) return;
        await _concat.add(source);
        await _player.seek(startAt, index: 0);
        await _player.setVolume(1.0);

        final playAttempt = _player.play();
        unawaited(playAttempt.catchError((Object error, StackTrace stackTrace) {
          debugPrint('[Hoist] playback failed: $error');
        }));
        try {
          if (!_player.playing) {
            await _player.playingStream
                .firstWhere((playing) => playing)
                .timeout(const Duration(seconds: 5));
          }
          started = _player.playing;
        } on TimeoutException {
          started = false;
        }

        if (started) {
          unawaited(_persistQueue());
          unawaited(_maybeAppendRelated());
        }
      });
    } catch (e) {
      debugPrint('[Hoist] resume failed: $e');
      return false;
    }
    return started;
  }

  void clearWarmedHoist() {
    _warmRequest++;
    _warmedTrack = null;
    _warmedUrl = null;
  }

  // ---------------------------------------------------------------------
  //  Public read-only state
  // ---------------------------------------------------------------------

  Stream<Duration> get positionStream => _player.positionStream;
  Stream<Duration?> get durationStream => _player.durationStream;
  Stream<bool> get playingStream => _player.playingStream;
  bool get playing => _player.playing;
  Duration get position => _player.position;
  Duration? get duration => _player.duration;
  bool get isNativeSmartMix => false;
  AudioPlayer get rawPlayer => _player;
  List<Track> get currentQueue => List.unmodifiable(_queue);
  int get currentIndex => _currentIndex;

  final BehaviorSubject<ProgressData> _progressSubject =
      BehaviorSubject<ProgressData>.seeded(
    const ProgressData(
      position: Duration.zero,
      duration: Duration.zero,
      playing: false,
    ),
  );

  StreamSubscription? _progressPosSub;
  StreamSubscription? _progressDurSub;
  StreamSubscription? _progressPlaySub;

  void _bindProgress() {
    _progressPosSub?.cancel();
    _progressDurSub?.cancel();
    _progressPlaySub?.cancel();

    Duration pos = _player.position;
    Duration? dur = _player.duration;
    bool playing = _player.playing;

    void emit() {
      _progressSubject.add(ProgressData(
        position: pos,
        duration: dur ?? Duration.zero,
        playing: playing,
      ));
    }

    _progressPosSub = _player.positionStream.listen((p) {
      pos = p;
      emit();
    });
    _progressDurSub = _player.durationStream.listen((d) {
      dur = d;
      emit();
    });
    _progressPlaySub = _player.playingStream.listen((p) {
      playing = p;
      emit();
    });
    emit();
  }

  Stream<ProgressData> get progressStream => _progressSubject.stream;

  Track? get currentTrack => _currentIndex >= 0 && _currentIndex < _queue.length
      ? _queue[_currentIndex]
      : null;

  // ---------------------------------------------------------------------
  //  Internal
  // ---------------------------------------------------------------------

  void _broadcastState(PlaybackEvent event) {
    final playing = _player.playing;
    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.stop,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 3],
      processingState: const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[_player.processingState]!,
      playing: playing,
      updatePosition: _player.position,
      bufferedPosition: _player.bufferedPosition,
      speed: _player.speed,
      queueIndex: _currentIndex,
    ));
  }

  /// Release every long-lived resource this handler owns. Not part of a
  /// normal app session (the handler lives for the whole process), but
  /// prevents leaks if it's ever recreated (e.g. hot restart, tests).
  Future<void> onClose() async {
    if (_closing) return;
    _closing = true;
    _crossfadeWatchdog?.cancel();
    _sleepTimerTask?.cancel();
    // Invalidate queued recovery work and let any active playlist mutation
    // finish before just_audio unregisters its native method channel.
    await _supersedePlaybackRecovery();
    _activeRecoveryGroups.clear();
    await _eventSub?.cancel();
    await _stateSub?.cancel();
    await _indexSub?.cancel();
    await _durationSub?.cancel();
    await _progressPosSub?.cancel();
    await _progressDurSub?.cancel();
    await _progressPlaySub?.cancel();
    await _player.dispose();
    await _crossfadeLazy?.dispose();
    await shuffleMode.close();
    await repeatMode.close();
    await sleepTimer.close();
    await errorEvents.close();
    await _progressSubject.close();
    _yt.dispose();
  }

  /// Public converter so providers can map the broadcast `queue` of
  /// MediaItems back into Tracks for the UI.
  Track trackFromMediaItem(MediaItem mediaItem) =>
      _trackFromMediaItem(mediaItem);

  Track _trackFromMediaItem(MediaItem mediaItem) => Track(
        id: mediaItem.id,
        title: mediaItem.title,
        artist: mediaItem.artist ?? 'Unknown',
        album: mediaItem.album,
        thumbnailUrl: mediaItem.artUri?.toString() ?? '',
        duration: mediaItem.duration ?? Duration.zero,
        sourceVideoId: mediaItem.extras?['videoId'] as String? ?? '',
        addedAt: DateTime.now(),
      );
}

class _PlaybackFailure {
  const _PlaybackFailure({
    required this.source,
    required this.track,
    required this.concatIndex,
    required this.queueIndex,
    required this.queueGeneration,
    required this.intentGeneration,
    required this.position,
    required this.shouldPlay,
  });

  final AudioSource source;
  final Track track;
  final int concatIndex;
  final int queueIndex;
  final int queueGeneration;
  final int intentGeneration;
  final Duration position;
  final bool shouldPlay;
}

class _RecoverySuperseded implements Exception {
  const _RecoverySuperseded();
}
