import 'dart:async';

import 'package:flutter/services.dart';

class NativeSmartMixStatus {
  const NativeSmartMixStatus({
    required this.event,
    required this.state,
    required this.playing,
    required this.position,
    required this.duration,
    required this.activeQueueIndex,
    required this.transitionProgress,
    required this.audioTrackUnderruns,
    required this.bufferedFrames,
    required this.preparationInFlight,
    required this.conversionActive,
    this.preparingQueueIndex,
    this.outputSampleRate,
    this.outputChannelCount,
    this.primarySourceSampleRate,
    this.primarySourceChannelCount,
    this.incomingSourceSampleRate,
    this.incomingSourceChannelCount,
    this.primaryLoudnessLufs,
    this.primaryTruePeakDbfs,
    this.primaryCueInMs,
    this.primaryCueConfidence = 0,
    this.primaryBpm,
    this.primaryBeatPeriodMs,
    this.primaryFirstBeatMs,
    this.primaryRhythmConfidence = 0,
    this.primaryRhythmReliable = false,
    this.incomingLoudnessLufs,
    this.incomingTruePeakDbfs,
    this.incomingCueInMs,
    this.incomingCueConfidence = 0,
    this.incomingBpm,
    this.incomingBeatPeriodMs,
    this.incomingFirstBeatMs,
    this.incomingRhythmConfidence = 0,
    this.incomingRhythmReliable = false,
    this.primaryAppliedGainDb = 0,
    this.incomingAppliedGainDb = 0,
    this.targetIncomingGainDb,
    this.primaryCueOutMs,
    this.primaryCueOutConfidence = 0,
    this.primaryCueOutReliable = false,
    this.primaryTrailingSilenceMs = 0,
    this.primaryFadeDetected = false,
    this.primaryKeyName,
    this.primaryKeyConfidence = 0,
    this.primaryKeyReliable = false,
    this.incomingKeyName,
    this.incomingKeyConfidence = 0,
    this.incomingKeyReliable = false,
    this.requestedIncomingOffsetMs,
    this.effectiveIncomingOffsetMs,
    this.transitionMode,
    this.transitionConfidence = 0,
    this.transitionReason,
    this.tempoRatio = 1,
    this.tempoProcessingActive = false,
    this.keyCompatibility,
    this.backend,
    this.focusState,
    this.fallbackReason,
    this.lastError,
    this.errorCode,
    this.recoverable = true,
  });

  final String event;
  final String state;
  final bool playing;
  final Duration position;
  final Duration duration;
  final int? activeQueueIndex;
  final double transitionProgress;
  final int audioTrackUnderruns;
  final int bufferedFrames;
  final bool preparationInFlight;
  final int? preparingQueueIndex;
  final bool conversionActive;
  final int? outputSampleRate;
  final int? outputChannelCount;
  final int? primarySourceSampleRate;
  final int? primarySourceChannelCount;
  final int? incomingSourceSampleRate;
  final int? incomingSourceChannelCount;
  final double? primaryLoudnessLufs;
  final double? primaryTruePeakDbfs;
  final int? primaryCueInMs;
  final double primaryCueConfidence;
  final double? primaryBpm;
  final double? primaryBeatPeriodMs;
  final int? primaryFirstBeatMs;
  final double primaryRhythmConfidence;
  final bool primaryRhythmReliable;
  final double? incomingLoudnessLufs;
  final double? incomingTruePeakDbfs;
  final int? incomingCueInMs;
  final double incomingCueConfidence;
  final double? incomingBpm;
  final double? incomingBeatPeriodMs;
  final int? incomingFirstBeatMs;
  final double incomingRhythmConfidence;
  final bool incomingRhythmReliable;
  final double primaryAppliedGainDb;
  final double incomingAppliedGainDb;
  final double? targetIncomingGainDb;
  final int? primaryCueOutMs;
  final double primaryCueOutConfidence;
  final bool primaryCueOutReliable;
  final int primaryTrailingSilenceMs;
  final bool primaryFadeDetected;
  final String? primaryKeyName;
  final double primaryKeyConfidence;
  final bool primaryKeyReliable;
  final String? incomingKeyName;
  final double incomingKeyConfidence;
  final bool incomingKeyReliable;
  final int? requestedIncomingOffsetMs;
  final int? effectiveIncomingOffsetMs;
  final String? transitionMode;
  final double transitionConfidence;
  final String? transitionReason;
  final double tempoRatio;
  final bool tempoProcessingActive;
  final String? keyCompatibility;
  final String? backend;
  final String? focusState;
  final String? fallbackReason;
  final String? lastError;
  final String? errorCode;
  final bool recoverable;

  factory NativeSmartMixStatus.fromMap(Map<dynamic, dynamic> map) {
    int integer(String key) => (map[key] as num?)?.toInt() ?? 0;
    int? nullableInteger(String key) => (map[key] as num?)?.toInt();
    double? decimal(String key) => (map[key] as num?)?.toDouble();
    return NativeSmartMixStatus(
      event: map['event']?.toString() ?? 'status',
      state: map['state']?.toString() ?? 'unknown',
      playing: map['playing'] == true,
      position: Duration(milliseconds: integer('positionMs')),
      duration: Duration(milliseconds: integer('durationMs')),
      activeQueueIndex: nullableInteger('activeQueueIndex'),
      transitionProgress: decimal('transitionProgress') ?? 0,
      audioTrackUnderruns: integer('audioTrackUnderruns'),
      bufferedFrames: integer('bufferedFrames'),
      preparationInFlight: map['preparationInFlight'] == true,
      preparingQueueIndex: nullableInteger('preparingQueueIndex'),
      conversionActive: map['conversionActive'] == true,
      outputSampleRate: nullableInteger('outputSampleRate'),
      outputChannelCount: nullableInteger('outputChannelCount'),
      primarySourceSampleRate: nullableInteger('primarySourceSampleRate'),
      primarySourceChannelCount: nullableInteger('primarySourceChannelCount'),
      incomingSourceSampleRate: nullableInteger('incomingSourceSampleRate'),
      incomingSourceChannelCount: nullableInteger('incomingSourceChannelCount'),
      primaryLoudnessLufs: decimal('primaryLoudnessLufs'),
      primaryTruePeakDbfs: decimal('primaryTruePeakDbfs'),
      primaryCueInMs: nullableInteger('primaryCueInMs'),
      primaryCueConfidence: decimal('primaryCueConfidence') ?? 0,
      primaryBpm: decimal('primaryBpm'),
      primaryBeatPeriodMs: decimal('primaryBeatPeriodMs'),
      primaryFirstBeatMs: nullableInteger('primaryFirstBeatMs'),
      primaryRhythmConfidence: decimal('primaryRhythmConfidence') ?? 0,
      primaryRhythmReliable: map['primaryRhythmReliable'] == true,
      incomingLoudnessLufs: decimal('incomingLoudnessLufs'),
      incomingTruePeakDbfs: decimal('incomingTruePeakDbfs'),
      incomingCueInMs: nullableInteger('incomingCueInMs'),
      incomingCueConfidence: decimal('incomingCueConfidence') ?? 0,
      incomingBpm: decimal('incomingBpm'),
      incomingBeatPeriodMs: decimal('incomingBeatPeriodMs'),
      incomingFirstBeatMs: nullableInteger('incomingFirstBeatMs'),
      incomingRhythmConfidence: decimal('incomingRhythmConfidence') ?? 0,
      incomingRhythmReliable: map['incomingRhythmReliable'] == true,
      primaryAppliedGainDb: decimal('primaryAppliedGainDb') ?? 0,
      incomingAppliedGainDb: decimal('incomingAppliedGainDb') ?? 0,
      targetIncomingGainDb: decimal('targetIncomingGainDb'),
      primaryCueOutMs: nullableInteger('primaryCueOutMs'),
      primaryCueOutConfidence: decimal('primaryCueOutConfidence') ?? 0,
      primaryCueOutReliable: map['primaryCueOutReliable'] == true,
      primaryTrailingSilenceMs: integer('primaryTrailingSilenceMs'),
      primaryFadeDetected: map['primaryFadeDetected'] == true,
      primaryKeyName: map['primaryKeyName']?.toString(),
      primaryKeyConfidence: decimal('primaryKeyConfidence') ?? 0,
      primaryKeyReliable: map['primaryKeyReliable'] == true,
      incomingKeyName: map['incomingKeyName']?.toString(),
      incomingKeyConfidence: decimal('incomingKeyConfidence') ?? 0,
      incomingKeyReliable: map['incomingKeyReliable'] == true,
      requestedIncomingOffsetMs: nullableInteger('requestedIncomingOffsetMs'),
      effectiveIncomingOffsetMs: nullableInteger('effectiveIncomingOffsetMs'),
      transitionMode: map['transitionMode']?.toString(),
      transitionConfidence: decimal('transitionConfidence') ?? 0,
      transitionReason: map['transitionReason']?.toString(),
      tempoRatio: decimal('tempoRatio') ?? 1,
      tempoProcessingActive: map['tempoProcessingActive'] == true,
      keyCompatibility: map['keyCompatibility']?.toString(),
      backend: map['backend']?.toString(),
      focusState: map['focusState']?.toString(),
      fallbackReason: map['fallbackReason']?.toString(),
      lastError: map['lastError']?.toString() ?? map['message']?.toString(),
      errorCode: map['code']?.toString(),
      recoverable: map['recoverable'] != false,
    );
  }
}

class NativeSmartMixBridge {
  static const MethodChannel _methods =
      MethodChannel('mewsify/smart_mix/methods');
  static const EventChannel _events = EventChannel('mewsify/smart_mix/events');

  Stream<NativeSmartMixStatus>? _statusStream;

  Stream<NativeSmartMixStatus> get statuses => _statusStream ??= _events
      .receiveBroadcastStream()
      .map((event) => NativeSmartMixStatus.fromMap(
          Map<dynamic, dynamic>.from(event as Map)));

  Future<Map<dynamic, dynamic>> _invoke(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    final result = await _methods.invokeMethod<Object?>(method, arguments);
    return result is Map ? Map<dynamic, dynamic>.from(result) : const {};
  }

  Future<void> preparePair({
    required String primaryUrl,
    required int primaryIndex,
    String? secondaryUrl,
    int? secondaryIndex,
  }) async {
    await _invoke('preparePair', <String, Object?>{
      'primaryUrl': primaryUrl,
      'primaryIndex': primaryIndex,
      if (secondaryUrl != null) 'secondaryUrl': secondaryUrl,
      if (secondaryIndex != null) 'secondaryIndex': secondaryIndex,
    });
  }

  Future<void> prepareNext(String url, int queueIndex) =>
      _invoke('prepareNext', {'url': url, 'index': queueIndex});

  Future<void> play() => _invoke('play');
  Future<void> pause() => _invoke('pause');
  Future<void> seek(Duration position) =>
      _invoke('seek', {'positionMs': position.inMilliseconds});
  Future<void> setTransition({
    required Duration duration,
    Duration incomingOffset = Duration.zero,
  }) =>
      _invoke('setTransition', {
        'durationMs': duration.inMilliseconds,
        'incomingOffsetMs': incomingOffset.inMilliseconds,
      });

  Future<void> cancelTransition() => _invoke('cancelTransition');
  Future<void> stop() => _invoke('stop');
  Future<void> dispose() => _invoke('dispose');
  Future<Map<dynamic, dynamic>> diagnostics() => _invoke('getDiagnostics');
}
