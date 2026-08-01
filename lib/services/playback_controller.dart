import 'package:audio_service/audio_service.dart';
import 'package:rxdart/rxdart.dart';

import '../data/models/track.dart';

/// Backend-neutral playback surface used by UI and process-wide services.
/// Exactly one implementation is constructed at process startup.
abstract class PlaybackController extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  Future<void> get ready;

  BehaviorSubject<bool> get shuffleMode;
  BehaviorSubject<PlaybackRepeat> get repeatMode;
  BehaviorSubject<Duration?> get sleepTimer;
  BehaviorSubject<String?> get errorEvents;

  Stream<Duration> get positionStream;
  Stream<Duration?> get durationStream;
  Stream<bool> get playingStream;
  Stream<ProgressData> get progressStream;

  bool get playing;
  Duration get position;
  Duration? get duration;
  List<Track> get currentQueue;
  int get currentIndex;
  Track? get currentTrack;
  bool get isNativeSmartMix;

  Future<void> setQueue(List<Track> tracks, {int startIndex = 0});
  Future<void> playWithAutoplay(Track seed);
  Future<void> playNext(Track track);
  Future<void> startRadio(Track seed);
  Future<void> smartShuffle();
  Future<void> toggleShuffle();
  Future<void> cycleRepeat();
  Future<void> setSleepTimer(Duration? duration);
  Future<void> dismiss();
  Future<void> moveQueueItem(int oldIndex, int newIndex);
  Future<bool> prepareForBackgroundHoist(Track track);
  Future<bool> resumeWarmedHoist({
    required String videoId,
    required Duration startAt,
  });
  void clearWarmedHoist();
  Track trackFromMediaItem(MediaItem mediaItem);
}

class ProgressData {
  const ProgressData({
    required this.position,
    required this.duration,
    required this.playing,
  });

  final Duration position;
  final Duration duration;
  final bool playing;
}

enum PlaybackRepeat { off, all, one }
