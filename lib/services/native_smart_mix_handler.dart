import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:rxdart/rxdart.dart';

import '../data/models/track.dart';
import '../data/sources/youtube_source.dart';
import 'native_smart_mix_bridge.dart';
import 'playback_controller.dart';

/// Experimental Android/iOS native backend. It never constructs a just_audio
/// player; both decoder decks and the single output clock live in the selected
/// platform engine.
class NativeSmartMixAudioHandler extends PlaybackController {
  NativeSmartMixAudioHandler(this._yt, {NativeSmartMixBridge? bridge})
      : _bridge = bridge ?? NativeSmartMixBridge() {
    ready = _init();
  }

  final YouTubeSource _yt;
  final NativeSmartMixBridge _bridge;
  final List<Track> _queue = <Track>[];

  @override
  late final Future<void> ready;
  @override
  final BehaviorSubject<bool> shuffleMode = BehaviorSubject.seeded(false);
  @override
  final BehaviorSubject<PlaybackRepeat> repeatMode =
      BehaviorSubject.seeded(PlaybackRepeat.off);
  @override
  final BehaviorSubject<Duration?> sleepTimer = BehaviorSubject.seeded(null);
  @override
  final BehaviorSubject<String?> errorEvents = BehaviorSubject.seeded(null);

  final BehaviorSubject<ProgressData> _progress = BehaviorSubject.seeded(
    const ProgressData(
      position: Duration.zero,
      duration: Duration.zero,
      playing: false,
    ),
  );
  final BehaviorSubject<Duration> _positions =
      BehaviorSubject.seeded(Duration.zero);
  final BehaviorSubject<Duration?> _durations = BehaviorSubject.seeded(null);
  final BehaviorSubject<bool> _playing = BehaviorSubject.seeded(false);
  final BehaviorSubject<NativeSmartMixStatus> _nativeStatuses =
      BehaviorSubject<NativeSmartMixStatus>();
  StreamSubscription<NativeSmartMixStatus>? _statusSubscription;
  Timer? _sleepTimerTask;
  int _currentIndex = 0;
  int _operation = 0;
  int _queueGeneration = 0;
  int _followingOperation = 0;
  bool _desiredPlaying = false;
  bool _hardCutInFlight = false;
  bool _completionInFlight = false;
  Track? _warmedTrack;
  String? _warmedUrl;
  List<Track>? _preShuffleQueue;

  bool _sameTrackIdentity(Track left, Track right) =>
      left.id == right.id && left.sourceVideoId == right.sourceVideoId;

  void _markQueueStructureChanged() {
    _queueGeneration++;
    _followingOperation++;
  }

  Future<void> _init() async {
    _statusSubscription = _bridge.statuses.listen(
      _onStatus,
      onError: (Object error, StackTrace stackTrace) {
        debugPrint('[NativeSmartMix] event stream failed: $error');
        errorEvents.add('Native Smart Mix connection failed');
      },
    );
    await _bridge.diagnostics();
    _restoreQueue();
  }

  @override
  Stream<Duration> get positionStream => _positions.stream;
  @override
  Stream<Duration?> get durationStream => _durations.stream;
  @override
  Stream<bool> get playingStream => _playing.stream;
  @override
  Stream<ProgressData> get progressStream => _progress.stream;
  @override
  bool get playing => _playing.value;
  @override
  Duration get position => _positions.value;
  @override
  Duration? get duration => _durations.value;
  @override
  List<Track> get currentQueue => List<Track>.unmodifiable(_queue);
  @override
  int get currentIndex => _currentIndex;
  @override
  Track? get currentTrack => _currentIndex >= 0 && _currentIndex < _queue.length
      ? _queue[_currentIndex]
      : null;
  @override
  bool get isNativeSmartMix => true;

  ValueStream<NativeSmartMixStatus> get nativeStatusStream =>
      _nativeStatuses.stream;

  void _onStatus(NativeSmartMixStatus status) {
    _nativeStatuses.add(status);
    final index = status.activeQueueIndex;
    if (index != null && index >= 0 && index < _queue.length) {
      final changed = index != _currentIndex;
      _currentIndex = index;
      if (changed || mediaItem.valueOrNull?.id != _queue[index].id) {
        mediaItem.add(_queue[index].toMediaItem());
      }
    }
    _positions.add(status.position);
    _durations.add(status.duration == Duration.zero ? null : status.duration);
    _playing.add(status.playing);
    _progress.add(ProgressData(
      position: status.position,
      duration: status.duration,
      playing: status.playing,
    ));
    _broadcastState(status);

    if (status.event == 'error') {
      final message = status.lastError ?? status.fallbackReason;
      if (message != null && message.isNotEmpty) {
        debugPrint('[NativeSmartMix] ${status.errorCode}: $message');
        if (!status.recoverable) errorEvents.add('Smart Mix stopped: $message');
      }
    }
    if (status.event == 'transitionComplete') {
      unawaited(_prepareFollowing(_currentIndex + 1));
      unawaited(_persistQueue());
    }
    final remaining = status.duration - status.position;
    if (!_hardCutInFlight &&
        status.playing &&
        status.fallbackReason != null &&
        remaining > Duration.zero &&
        remaining <= const Duration(milliseconds: 450) &&
        _currentIndex + 1 < _queue.length) {
      _hardCutInFlight = true;
      unawaited(skipToNext().whenComplete(() => _hardCutInFlight = false));
    }
    if (status.state == 'completed' && !_completionInFlight) {
      _completionInFlight = true;
      unawaited(
        _onCompleted().whenComplete(() => _completionInFlight = false),
      );
    }
  }

  void _broadcastState(NativeSmartMixStatus status) {
    final processing = switch (status.state) {
      'preparing' => AudioProcessingState.loading,
      'ready' ||
      'playing' ||
      'transitioning' ||
      'draining' ||
      'paused' ||
      'stopped' =>
        AudioProcessingState.ready,
      'completed' => AudioProcessingState.completed,
      'error' => AudioProcessingState.error,
      _ => AudioProcessingState.idle,
    };
    final sampleRate = status.outputSampleRate;
    final bufferedDuration = sampleRate == null || sampleRate <= 0
        ? Duration.zero
        : Duration(
            microseconds: status.bufferedFrames *
                Duration.microsecondsPerSecond ~/
                sampleRate,
          );
    var bufferedPosition = status.position + bufferedDuration;
    if (status.duration > Duration.zero && bufferedPosition > status.duration) {
      bufferedPosition = status.duration;
    }
    playbackState.add(playbackState.value.copyWith(
      controls: <MediaControl>[
        MediaControl.skipToPrevious,
        if (status.playing) MediaControl.pause else MediaControl.play,
        MediaControl.stop,
        MediaControl.skipToNext,
      ],
      systemActions: const <MediaAction>{MediaAction.seek},
      androidCompactActionIndices: const <int>[0, 1, 3],
      processingState: processing,
      playing: status.playing,
      updatePosition: status.position,
      bufferedPosition: bufferedPosition,
      queueIndex: _currentIndex,
    ));
  }

  Duration get _transitionDuration {
    if (!Hive.isBoxOpen('settings')) return const Duration(seconds: 5);
    final value = Hive.box('settings').get('crossfadeSeconds');
    final seconds = value is int ? value.clamp(0, 12) : 5;
    // A 1 ms native transition is the hard-cut path while retaining native
    // end-of-track promotion of the already prepared incoming deck.
    return Duration(milliseconds: seconds == 0 ? 1 : seconds * 1000);
  }

  Future<void> _scheduleNativeTransition() async {
    try {
      await _bridge.setTransition(duration: _transitionDuration);
    } catch (error) {
      debugPrint('[NativeSmartMix] transition unavailable: $error');
    }
  }

  Future<void> _prepareAt(
    int index, {
    Duration startAt = Duration.zero,
    bool playWhenReady = true,
  }) async {
    if (index < 0 || index >= _queue.length) return;
    final operation = ++_operation;
    _followingOperation++;
    final primaryTrack = _queue[index];
    mediaItem.add(primaryTrack.toMediaItem());

    final primaryUrl =
        await _yt.resolveNativeAudioUrl(primaryTrack.sourceVideoId);
    if (operation != _operation) return;

    // Start the primary as soon as it is ready. Cue/key analysis for the next
    // deck is intentionally performed later on the native preparation worker,
    // never serially on this startup path or on the real-time mixer thread.
    await _bridge.preparePair(
      primaryUrl: primaryUrl,
      primaryIndex: index,
    );
    if (operation != _operation) return;
    _currentIndex = index;
    if (startAt > Duration.zero) await _bridge.seek(startAt);
    if (playWhenReady) {
      _desiredPlaying = true;
      await _bridge.play();
    }
    if (index + 1 < _queue.length) {
      unawaited(_prepareFollowing(index + 1));
    }
    unawaited(_persistQueue());
  }

  Future<void> _prepareFollowing(int index) async {
    if (index < 0 || index >= _queue.length) return;
    final operation = ++_followingOperation;
    final queueGeneration = _queueGeneration;
    final primaryIndex = _currentIndex;
    if (primaryIndex < 0 || primaryIndex >= _queue.length) return;
    final primaryTrack = _queue[primaryIndex];
    final nextTrack = _queue[index];

    bool isCurrent() =>
        operation == _followingOperation &&
        queueGeneration == _queueGeneration &&
        _currentIndex == primaryIndex &&
        index == _currentIndex + 1 &&
        primaryIndex < _queue.length &&
        index < _queue.length &&
        _sameTrackIdentity(_queue[primaryIndex], primaryTrack) &&
        _sameTrackIdentity(_queue[index], nextTrack);

    try {
      final url = await _yt.resolveNativeAudioUrl(nextTrack.sourceVideoId);
      if (!isCurrent()) return;
      await _bridge.prepareNext(url, index);
      if (!isCurrent()) return;
      await _scheduleNativeTransition();
    } catch (error) {
      if (isCurrent()) {
        debugPrint('[NativeSmartMix] next deck unavailable: $error');
      }
    }
  }

  Future<void> _onCompleted() async {
    if (repeatMode.value == PlaybackRepeat.one && currentTrack != null) {
      await _prepareAt(_currentIndex);
      return;
    }
    if (_currentIndex + 1 < _queue.length) {
      await _prepareAt(_currentIndex + 1);
      return;
    }
    if (repeatMode.value == PlaybackRepeat.all && _queue.isNotEmpty) {
      await _prepareAt(0);
      return;
    }
    await _appendRelated();
    if (_currentIndex + 1 < _queue.length) {
      await _prepareAt(_currentIndex + 1);
    }
  }

  @override
  Future<void> setQueue(List<Track> tracks, {int startIndex = 0}) async {
    _operation++;
    _markQueueStructureChanged();
    _queue
      ..clear()
      ..addAll(tracks);
    queue.add(_queue.map((track) => track.toMediaItem()).toList());
    if (_queue.isEmpty) {
      _currentIndex = 0;
      mediaItem.add(null);
      await _bridge.stop();
      return;
    }
    await _prepareAt(startIndex.clamp(0, _queue.length - 1));
  }

  @override
  Future<void> playWithAutoplay(Track seed) async {
    await setQueue(<Track>[seed]);
    unawaited(_appendRelated().then((_) => _prepareFollowing(1)));
  }

  Future<void> _appendRelated() async {
    if (_queue.isEmpty) return;
    final queueGeneration = _queueGeneration;
    final seed = _queue.last;
    try {
      final related = await _yt.related(seed.sourceVideoId, limit: 12);
      if (queueGeneration != _queueGeneration ||
          _queue.isEmpty ||
          !_sameTrackIdentity(_queue.last, seed)) {
        return;
      }
      final existing = _queue.map((track) => track.id).toSet();
      final additions = related
          .where((track) => !existing.contains(track.id))
          .where((track) =>
              track.duration == Duration.zero ||
              (track.duration >= const Duration(seconds: 45) &&
                  track.duration <= const Duration(minutes: 10)))
          .take(8)
          .toList();
      if (additions.isEmpty ||
          queueGeneration != _queueGeneration ||
          _queue.isEmpty ||
          !_sameTrackIdentity(_queue.last, seed)) {
        return;
      }
      _markQueueStructureChanged();
      _queue.addAll(additions);
      queue.add(_queue.map((track) => track.toMediaItem()).toList());
      unawaited(_persistQueue());
    } catch (error) {
      debugPrint('[NativeSmartMix] autoplay fetch failed: $error');
    }
  }

  @override
  Future<void> play() async {
    _desiredPlaying = true;
    await _bridge.play();
  }

  @override
  Future<void> pause() async {
    _desiredPlaying = false;
    await _bridge.pause();
    unawaited(_persistQueue());
  }

  @override
  Future<void> seek(Duration position) async {
    await _bridge.seek(position);
    if (_currentIndex + 1 < _queue.length) {
      await _scheduleNativeTransition();
    }
  }

  @override
  Future<void> stop() async {
    _desiredPlaying = false;
    await _bridge.stop();
    await super.stop();
  }

  @override
  Future<void> skipToNext() async {
    if (_currentIndex + 1 >= _queue.length) {
      await _appendRelated();
    }
    if (_currentIndex + 1 < _queue.length) {
      await _prepareAt(_currentIndex + 1, playWhenReady: _desiredPlaying);
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (position > const Duration(seconds: 3) || _currentIndex == 0) {
      await seek(Duration.zero);
      return;
    }
    await _prepareAt(_currentIndex - 1, playWhenReady: _desiredPlaying);
  }

  @override
  Future<void> skipToQueueItem(int index) =>
      _prepareAt(index, playWhenReady: _desiredPlaying || playing);

  @override
  Future<void> addQueueItem(MediaItem mediaItem) async {
    _markQueueStructureChanged();
    _queue.add(trackFromMediaItem(mediaItem));
    queue.add(_queue.map((track) => track.toMediaItem()).toList());
    if (_queue.length == _currentIndex + 2) {
      unawaited(_prepareFollowing(_currentIndex + 1));
    }
    unawaited(_persistQueue());
  }

  @override
  Future<void> playNext(Track track) async {
    final index = (_currentIndex + 1).clamp(0, _queue.length);
    _markQueueStructureChanged();
    _queue.insert(index, track);
    queue.add(_queue.map((item) => item.toMediaItem()).toList());
    await _bridge.cancelTransition();
    await _prepareFollowing(index);
    unawaited(_persistQueue());
  }

  @override
  Future<void> removeQueueItemAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    final removingCurrent = index == _currentIndex;
    _markQueueStructureChanged();
    _queue.removeAt(index);
    if (_queue.isEmpty) {
      await dismiss();
      return;
    }
    if (index < _currentIndex) _currentIndex--;
    queue.add(_queue.map((item) => item.toMediaItem()).toList());
    if (removingCurrent) {
      await _prepareAt(_currentIndex.clamp(0, _queue.length - 1));
    } else if (index == _currentIndex + 1) {
      await _bridge.cancelTransition();
      await _prepareFollowing(index);
    }
    unawaited(_persistQueue());
  }

  @override
  Future<void> moveQueueItem(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= _queue.length) return;
    if (newIndex < 0 || newIndex >= _queue.length || oldIndex == newIndex) {
      return;
    }
    final active = currentTrack;
    final track = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, track);
    _markQueueStructureChanged();
    if (active != null) _currentIndex = _queue.indexOf(active);
    queue.add(_queue.map((item) => item.toMediaItem()).toList());
    await _bridge.cancelTransition();
    await _prepareFollowing(_currentIndex + 1);
    unawaited(_persistQueue());
  }

  @override
  Future<void> toggleShuffle() async {
    if (_queue.isEmpty) return;
    final enabling = !shuffleMode.value;
    shuffleMode.add(enabling);
    final active = currentTrack;
    if (enabling) {
      _preShuffleQueue = List<Track>.of(_queue);
      final tail = _queue.sublist(_currentIndex + 1)..shuffle();
      _queue.replaceRange(_currentIndex + 1, _queue.length, tail);
    } else if (_preShuffleQueue != null) {
      final liveIds = _queue.map((track) => track.id).toSet();
      final restored = _preShuffleQueue!
          .where((track) => liveIds.contains(track.id))
          .toList();
      final restoredIds = restored.map((track) => track.id).toSet();
      restored.addAll(_queue.where((track) => !restoredIds.contains(track.id)));
      _queue
        ..clear()
        ..addAll(restored);
      _preShuffleQueue = null;
    }
    _markQueueStructureChanged();
    if (active != null) _currentIndex = _queue.indexOf(active);
    queue.add(_queue.map((track) => track.toMediaItem()).toList());
    await _bridge.cancelTransition();
    await _prepareFollowing(_currentIndex + 1);
  }

  @override
  Future<void> cycleRepeat() async {
    const modes = PlaybackRepeat.values;
    repeatMode.add(modes[(repeatMode.value.index + 1) % modes.length]);
  }

  @override
  Future<void> setSleepTimer(Duration? value) async {
    _sleepTimerTask?.cancel();
    sleepTimer.add(value);
    if (value != null) {
      _sleepTimerTask = Timer(value, () {
        unawaited(pause());
        sleepTimer.add(null);
      });
    }
  }

  @override
  Future<void> dismiss() async {
    _operation++;
    _desiredPlaying = false;
    await _bridge.stop();
    _markQueueStructureChanged();
    _queue.clear();
    _currentIndex = 0;
    queue.add(const <MediaItem>[]);
    mediaItem.add(null);
    await _persistQueue();
  }

  @override
  Future<void> startRadio(Track seed) => playWithAutoplay(seed);

  @override
  Future<void> smartShuffle() async {
    final favorites = Hive.isBoxOpen('favorites')
        ? Hive.box<Track>('favorites').values.toList()
        : <Track>[];
    final history = Hive.isBoxOpen('history')
        ? Hive.box<Track>('history').values.toList()
        : <Track>[];
    final library = <Track>{...favorites, ...history}.toList()..shuffle();
    if (library.isEmpty) return;
    final seed = library.first;
    List<Track> related = const <Track>[];
    try {
      related = await _yt.related(seed.sourceVideoId, limit: 20);
    } catch (_) {}
    final mixed = <Track>[];
    for (var i = 0; i < max(library.length, related.length); i++) {
      if (i < library.length) mixed.add(library[i]);
      if (i < related.length) mixed.add(related[i]);
      if (mixed.length >= 30) break;
    }
    shuffleMode.add(true);
    await setQueue(mixed.toSet().toList());
  }

  @override
  Future<bool> prepareForBackgroundHoist(Track track) async {
    try {
      _warmedUrl = await _yt.resolveNativeAudioUrl(track.sourceVideoId);
      _warmedTrack = track;
      return true;
    } catch (_) {
      _warmedUrl = null;
      _warmedTrack = null;
      return false;
    }
  }

  @override
  Future<bool> resumeWarmedHoist({
    required String videoId,
    required Duration startAt,
  }) async {
    final track = _warmedTrack;
    final url = _warmedUrl;
    if (track == null || url == null || track.sourceVideoId != videoId) {
      return false;
    }
    _operation++;
    _markQueueStructureChanged();
    _queue
      ..clear()
      ..add(track);
    _currentIndex = 0;
    queue.add(<MediaItem>[track.toMediaItem()]);
    mediaItem.add(track.toMediaItem());
    try {
      await _bridge.preparePair(primaryUrl: url, primaryIndex: 0);
      if (startAt > Duration.zero) await _bridge.seek(startAt);
      _desiredPlaying = true;
      await _bridge.play();
      unawaited(_appendRelated().then((_) => _prepareFollowing(1)));
      return true;
    } catch (error) {
      debugPrint('[NativeSmartMix] browser handoff failed: $error');
      return false;
    }
  }

  @override
  void clearWarmedHoist() {
    _warmedTrack = null;
    _warmedUrl = null;
  }

  @override
  Track trackFromMediaItem(MediaItem item) => Track(
        id: item.id,
        title: item.title,
        artist: item.artist ?? 'Unknown',
        album: item.album,
        thumbnailUrl: item.artUri?.toString() ?? '',
        duration: item.duration ?? Duration.zero,
        sourceVideoId: item.extras?['videoId'] as String? ?? '',
        addedAt: DateTime.now(),
      );

  static const _queueBoxName = 'queue';

  void _restoreQueue() {
    if (!Hive.isBoxOpen(_queueBoxName)) return;
    final box = Hive.box<Track>(_queueBoxName);
    _queue.addAll(box.values);
    if (_queue.isNotEmpty) {
      final raw = Hive.box('settings').get('queueIndex', defaultValue: 0);
      _currentIndex = raw is int ? raw.clamp(0, _queue.length - 1) : 0;
    }
  }

  Future<void> _persistQueue() async {
    if (!Hive.isBoxOpen(_queueBoxName)) return;
    final box = Hive.box<Track>(_queueBoxName);
    await box.clear();
    await box.addAll(_queue);
    if (Hive.isBoxOpen('settings')) {
      await Hive.box('settings').put('queueIndex', _currentIndex);
    }
  }

  Future<void> onClose() async {
    _sleepTimerTask?.cancel();
    await _statusSubscription?.cancel();
    await _bridge.dispose();
    await shuffleMode.close();
    await repeatMode.close();
    await sleepTimer.close();
    await errorEvents.close();
    await _positions.close();
    await _durations.close();
    await _playing.close();
    await _progress.close();
    await _nativeStatuses.close();
    _yt.dispose();
  }
}
