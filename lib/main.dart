import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import 'app.dart';
import 'data/models/playlist.dart';
import 'data/models/track.dart';
import 'data/sources/youtube_source.dart';
import 'services/audio_handler.dart';
import 'services/data_management_service.dart';
import 'services/deep_link_service.dart';
import 'services/diagnostic_service.dart';
import 'services/listening_stats_service.dart';
import 'services/native_smart_mix_handler.dart';
import 'services/playback_controller.dart';

late PlaybackController audioHandler;
late final YouTubeSource youtubeSource;
late final DeepLinkService deepLinkService;
late final ListeningStatsService listeningStatsService;
late final DiagnosticService diagnosticService;
late final DataManagementService dataManagementService;
late final StreamSubscription<String?> playerDiagnosticSubscription;
late final AppLifecycleListener appLifecycleListener;

void _recordDiagnostic(Future<void> operation) {
  unawaited(operation.catchError((Object _) {}));
}

void _flushListeningStatsBestEffort() {
  _recordDiagnostic(listeningStatsService.flush());
}

void _installDiagnosticHooks() {
  final previousFlutterHandler = FlutterError.onError;
  FlutterError.onError = (details) {
    _recordDiagnostic(
      diagnosticService.error(
        'Unhandled Flutter framework error',
        source: 'flutter',
        error: details.exception,
        stackTrace: details.stack,
      ),
    );
    previousFlutterHandler?.call(details);
  };

  final previousPlatformHandler = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stackTrace) {
    _recordDiagnostic(
      diagnosticService.error(
        'Unhandled asynchronous application error',
        source: 'platform',
        error: error,
        stackTrace: stackTrace,
      ),
    );
    return previousPlatformHandler?.call(error, stackTrace) ?? false;
  };
}

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  // Keep the native branded splash until the first complete Flutter frame is
  // rendered, then hand off directly without a second animated overlay.
  FlutterNativeSplash.preserve(widgetsBinding: binding);

  // Local storage for library, history, downloads and local-only insights.
  await Hive.initFlutter();
  Hive.registerAdapter(TrackAdapter());
  Hive.registerAdapter(PlaylistAdapter());
  await Future.wait<dynamic>([
    Hive.openBox<Track>('favorites'),
    Hive.openBox<Track>('history'),
    Hive.openBox<Track>('queue'),
    Hive.openBox<Playlist>('playlists'),
    Hive.openBox<String>('recent_searches'),
    Hive.openBox<dynamic>('settings'),
    Hive.openBox<dynamic>('listening_stats'),
    Hive.openBox<dynamic>('diagnostics'),
  ]);
  // Lyrics was removed from the product; erase any cache left by an older
  // installation so upgrades do not retain unused lyric content.
  await Hive.deleteBoxFromDisk('lyrics_cache');

  diagnosticService = DiagnosticService.fromOpenBox();
  dataManagementService = DataManagementService();
  _installDiagnosticHooks();

  /// Shared resolver/cache for audio, video, search and deep links. A
  /// single instance prevents each feature from repeating YouTube's
  /// multi-client manifest fallback for the same track.
  youtubeSource = YouTubeSource();

  // Background audio service. This sets up the foreground service on Android
  // and the audio session on iOS so playback survives backgrounding and
  // surfaces on the lock screen / notification shade.
  final nativeSmartMixSupported = !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);
  final persistedNativeSmartMixEnabled = Hive.box('settings').get(
        'nativeSmartMixEnabled',
        defaultValue: false,
      ) ==
      true;
  final nativeSmartMixEnabled =
      nativeSmartMixSupported && persistedNativeSmartMixEnabled;
  debugPrint(
    '[PlaybackBackend] persistedNativeSmartMix='
    '$persistedNativeSmartMixEnabled supported=$nativeSmartMixSupported '
    'selected=${nativeSmartMixEnabled ? 'native-smart-mix' : 'legacy-just-audio'}',
  );
  audioHandler = await AudioService.init<PlaybackController>(
    builder: () => nativeSmartMixEnabled
        ? NativeSmartMixAudioHandler(youtubeSource)
        : MelodyAudioHandler(youtubeSource),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.mewsify.audio',
      androidNotificationChannelName: 'MewSify Playback',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
      androidNotificationIcon: 'mipmap/ic_launcher',
    ),
  );
  await audioHandler.ready;
  debugPrint(
    '[PlaybackBackend] ${audioHandler.runtimeType} '
    'nativeSmartMix=${audioHandler.isNativeSmartMix}',
  );

  // Observe playback for the full process lifetime so listening before the
  // profile screen opens is still counted accurately.
  listeningStatsService = ListeningStatsService(audioHandler);
  // Retain this listener for the process lifetime. Lifecycle flushes commit
  // statistics only; they never dispose or pause the background audio service.
  appLifecycleListener = AppLifecycleListener(
    onPause: _flushListeningStatsBestEffort,
    onDetach: _flushListeningStatsBestEffort,
  );
  playerDiagnosticSubscription = audioHandler.errorEvents.listen((message) {
    if (message == null || message.trim().isEmpty) return;
    _recordDiagnostic(
      diagnosticService.warning(
        'Playback operation reported an error',
        source: 'audio',
        error: message,
      ),
    );
  });

  // Keep ownership of the listener for the lifetime of the process.
  deepLinkService = DeepLinkService(audioHandler, youtubeSource);
  unawaited(deepLinkService.start());

  runApp(const ProviderScope(child: MelodyApp()));
}
