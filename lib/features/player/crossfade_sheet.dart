import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../../core/providers.dart';
import '../../services/native_smart_mix_bridge.dart';
import '../../services/native_smart_mix_handler.dart';

/// Bottom sheet you can pop from the Now Playing extras row to change
/// crossfade duration + a couple of smart-mix toggles without leaving
/// the player. All settings persist in the Hive `settings` box so the
/// audio handler picks them up on the next transition.
class CrossfadeSheet extends ConsumerStatefulWidget {
  const CrossfadeSheet({super.key});

  static void show(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const CrossfadeSheet(),
    );
  }

  @override
  ConsumerState<CrossfadeSheet> createState() => _CrossfadeSheetState();
}

class _CrossfadeSheetState extends ConsumerState<CrossfadeSheet> {
  late int _seconds;
  late bool _auto;
  late bool _loudnessMatch;
  late bool _debug;
  late bool _nativeSmartMix;

  bool get _supportsNativeSmartMix =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Box get _box => Hive.box('settings');

  @override
  void initState() {
    super.initState();
    _seconds = _box.containsKey('crossfadeSeconds')
        ? (_box.get('crossfadeSeconds') as int).clamp(0, 12)
        : 5;
    _auto = _box.get('crossfadeAuto', defaultValue: false) as bool;
    _loudnessMatch =
        _box.get('crossfadeLoudnessMatch', defaultValue: true) as bool;
    _debug = _box.get('crossfadeDebug', defaultValue: false) as bool;
    _nativeSmartMix =
        _box.get('nativeSmartMixEnabled', defaultValue: false) as bool;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final playback = ref.watch(audioHandlerProvider);
    final nativeHandler =
        playback is NativeSmartMixAudioHandler ? playback : null;
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 16,
        bottom: 16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'Crossfade',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              Text(
                _seconds == 0
                    ? 'Off — songs change with no overlap'
                    : 'Songs blend for the last $_seconds seconds',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurface.withValues(alpha: 0.65),
                ),
              ),
              Row(
                children: [
                  Text('0',
                      style: TextStyle(
                          color: scheme.onSurface.withValues(alpha: 0.5))),
                  Expanded(
                    child: Slider(
                      value: _seconds.toDouble(),
                      min: 0,
                      max: 12,
                      divisions: 12,
                      label: _seconds == 0 ? 'Off' : '${_seconds}s',
                      onChanged: (v) {
                        setState(() => _seconds = v.round());
                        _box.put('crossfadeSeconds', _seconds);
                      },
                    ),
                  ),
                  Text('12',
                      style: TextStyle(
                          color: scheme.onSurface.withValues(alpha: 0.5))),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Auto duration'),
                subtitle: Text(
                  'Shorten the fade for short tracks (< 90 s) and lengthen it for long ones. '
                  'Uses the slider above as the max.',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                value: _auto,
                onChanged: (v) {
                  setState(() => _auto = v);
                  _box.put('crossfadeAuto', v);
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Match loudness'),
                subtitle: Text(
                  'Even out volume differences between quiet and loud tracks '
                  'so the mix stays smooth.',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                value: _loudnessMatch,
                onChanged: (v) {
                  setState(() => _loudnessMatch = v);
                  _box.put('crossfadeLoudnessMatch', v);
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Show fade events (debug)'),
                subtitle: Text(
                  'Snackbar messages when the fade preloads, fires, and '
                  'completes. Use to verify the fade is actually kicking in.',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                value: _debug,
                onChanged: (v) {
                  setState(() => _debug = v);
                  _box.put('crossfadeDebug', v);
                },
              ),
              if (_supportsNativeSmartMix) ...[
                const Divider(height: 20),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Native Smart Mix (developer preview)'),
                  subtitle: Text(
                    defaultTargetPlatform == TargetPlatform.iOS
                        ? 'Uses two AVAudioPlayerNode decks feeding one shared '
                            'AVAudioEngine clock. Baseline native crossfade; '
                            'restart required and disabled by default.'
                        : 'Uses two Android decoders feeding one shared PCM '
                            'clock with guarded musical planning. Experimental, '
                            'restart required, and disabled by default.',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurface.withValues(alpha: 0.65),
                    ),
                  ),
                  value: _nativeSmartMix,
                  onChanged: (value) async {
                    setState(() => _nativeSmartMix = value);
                    // Show while this sheet context is synchronously active.
                    // Looking up ScaffoldMessenger after the Hive await can
                    // race route dismissal and throw on a deactivated element.
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(
                        content:
                            Text('Restart MewSify to change playback engine'),
                      ),
                    );
                    await _box.put('nativeSmartMixEnabled', value);
                  },
                ),
                if (nativeHandler != null)
                  _NativeSmartMixDiagnostics(handler: nativeHandler),
              ],
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(Icons.info_outline,
                      size: 14, color: scheme.onSurface.withValues(alpha: 0.5)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _nativeSmartMix
                          ? defaultTargetPlatform == TargetPlatform.iOS
                              ? 'The iOS preview performs an equal-power overlap '
                                  'on one AVAudioEngine clock. Musical analysis '
                                  'and automatic beat/key planning currently '
                                  'remain Android-only.'
                              : 'The Android preview uses cue, loudness, beat, '
                                  'key, and guarded pitch-preserving tempo data. '
                                  'It falls back conservatively when confidence '
                                  'or device health is insufficient.'
                          : 'Crossfade overlaps the end of one track with the start '
                              'of the next using an equal-power volume blend.',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurface.withValues(alpha: 0.5),
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}

class _NativeSmartMixDiagnostics extends StatelessWidget {
  const _NativeSmartMixDiagnostics({required this.handler});

  final NativeSmartMixAudioHandler handler;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<NativeSmartMixStatus>(
      stream: handler.nativeStatusStream,
      initialData: handler.nativeStatusStream.valueOrNull,
      builder: (context, snapshot) {
        final status = snapshot.data;
        final scheme = Theme.of(context).colorScheme;
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(top: 8, bottom: 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.6),
            ),
          ),
          child: status == null
              ? const Text(
                  'Waiting for native engine diagnostics…',
                  style: TextStyle(fontSize: 11),
                )
              : _details(context, status),
        );
      },
    );
  }

  Widget _details(BuildContext context, NativeSmartMixStatus status) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final outputRate = status.outputSampleRate == null
        ? 'unknown rate'
        : '${(status.outputSampleRate! / 1000).toStringAsFixed(1)} kHz';
    final channels = switch (status.outputChannelCount) {
      1 => 'mono',
      2 => 'stereo',
      _ => 'unknown channels',
    };
    final preparation = status.preparationInFlight
        ? 'preparing queue ${status.preparingQueueIndex ?? '—'}'
        : 'next deck settled';
    return DefaultTextStyle(
      style: TextStyle(fontSize: 11, height: 1.35, color: muted),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Live native diagnostics',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurface,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 5),
          Text('Backend ${status.backend ?? 'unknown'}'),
          Text(
              '${status.state} • $preparation • focus ${status.focusState ?? '—'}'),
          Text(
            'Output $outputRate $channels • conversion '
            '${status.conversionActive ? 'active' : 'not needed'}',
          ),
          Text(
            'Current  ${_signal(status.primaryLoudnessLufs, status.primaryTruePeakDbfs, status.primaryCueInMs, status.primaryCueConfidence)}',
          ),
          Text(
            'Rhythm  ${_rhythm(status.primaryBpm, status.primaryRhythmConfidence, status.primaryRhythmReliable)}',
          ),
          Text(
            'Outro   ${_outro(status.primaryCueOutMs, status.primaryCueOutConfidence, status.primaryCueOutReliable, status.primaryTrailingSilenceMs, status.primaryFadeDetected)}',
          ),
          Text(
            'Key     ${_key(status.primaryKeyName, status.primaryKeyConfidence, status.primaryKeyReliable)}',
          ),
          Text(
            'Next     ${_signal(status.incomingLoudnessLufs, status.incomingTruePeakDbfs, status.incomingCueInMs, status.incomingCueConfidence)}',
          ),
          Text(
            'Next beat ${_rhythm(status.incomingBpm, status.incomingRhythmConfidence, status.incomingRhythmReliable)}',
          ),
          Text(
            'Next key ${_key(status.incomingKeyName, status.incomingKeyConfidence, status.incomingKeyReliable)}',
          ),
          Text(
            'Plan ${status.transitionMode ?? 'not armed'} • '
            '${(status.transitionConfidence * 100).round()}% • '
            'tempo ${status.tempoRatio.toStringAsFixed(3)}x '
            '${status.tempoProcessingActive ? '(active)' : ''}',
          ),
          if (status.transitionReason case final reason?)
            Text('Reason  $reason'),
          Text(
            'Transition ${(status.transitionProgress * 100).round()}% • '
            'underruns ${status.audioTrackUnderruns} • '
            'buffer ${status.bufferedFrames} frames',
          ),
          if (status.fallbackReason case final reason?) ...[
            const SizedBox(height: 3),
            Text(
              'Fallback: $reason',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    );
  }

  String _signal(double? lufs, double? peak, int? cueMs, double cueConfidence) {
    if (lufs == null || peak == null) return 'analysis unavailable';
    return '${lufs.toStringAsFixed(1)} LUFS • '
        '${peak.toStringAsFixed(1)} dBTP • cue ${cueMs ?? 0} ms '
        '(${(cueConfidence * 100).round()}%)';
  }

  String _rhythm(double? bpm, double confidence, bool reliable) {
    if (!reliable || bpm == null) return 'not confident';
    return '${bpm.toStringAsFixed(1)} BPM '
        '(${(confidence * 100).round()}%)';
  }

  String _outro(
    int? cueOutMs,
    double confidence,
    bool reliable,
    int trailingSilenceMs,
    bool fadeDetected,
  ) {
    if (!reliable || cueOutMs == null) return 'not confident';
    final fade = fadeDetected ? ' • fade' : '';
    return '$cueOutMs ms (${(confidence * 100).round()}%) • '
        'tail $trailingSilenceMs ms$fade';
  }

  String _key(String? name, double confidence, bool reliable) {
    if (!reliable || name == null || name.isEmpty) return 'not confident';
    return '$name (${(confidence * 100).round()}%)';
  }
}
