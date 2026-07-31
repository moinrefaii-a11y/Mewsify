import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/painting.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';

import '../data/models/playlist.dart';
import '../data/models/track.dart';

enum ManagedDataScope {
  imageCache,
  lyricsCache,
  diagnostics,
  recentSearches,
  listeningHistory,
  listeningStats,
}

class DataScopeStats {
  const DataScopeStats({
    required this.scope,
    required this.label,
    required this.isAvailable,
    this.entryCount,
    this.approximateBytes,
  });

  final ManagedDataScope scope;
  final String label;
  final bool isAvailable;
  final int? entryCount;
  final int? approximateBytes;
}

class DataManagementSnapshot {
  const DataManagementSnapshot({
    required this.generatedAt,
    required this.scopes,
  });

  final DateTime generatedAt;
  final List<DataScopeStats> scopes;

  DataScopeStats operator [](ManagedDataScope scope) =>
      scopes.firstWhere((item) => item.scope == scope);

  int get approximateCacheBytes => scopes
      .where((item) =>
          item.scope == ManagedDataScope.imageCache ||
          item.scope == ManagedDataScope.lyricsCache)
      .fold(0, (total, item) => total + (item.approximateBytes ?? 0));
}

/// Reports and clears independent local data scopes.
///
/// Hive boxes are never opened implicitly. Typed boxes are accessed with the
/// exact type used at startup so Hive does not reject an already-open box.
class DataManagementService {
  static const lyricsBoxName = 'lyrics_cache';
  static const diagnosticsBoxName = 'diagnostics';
  static const recentSearchesBoxName = 'recent_searches';
  static const historyBoxName = 'history';
  static const listeningStatsBoxName = 'listening_stats';

  Future<DataManagementSnapshot> inspect() async {
    final imageStats = await _inspectImageCache();
    final scopes = <DataScopeStats>[
      imageStats,
      await _inspectBox(
        ManagedDataScope.lyricsCache,
        'Lyrics cache',
        lyricsBoxName,
      ),
      await _inspectBox(
        ManagedDataScope.diagnostics,
        'Diagnostics',
        diagnosticsBoxName,
      ),
      await _inspectBox(
        ManagedDataScope.recentSearches,
        'Recent searches',
        recentSearchesBoxName,
      ),
      await _inspectBox(
        ManagedDataScope.listeningHistory,
        'Listening history',
        historyBoxName,
      ),
      await _inspectBox(
        ManagedDataScope.listeningStats,
        'Listening statistics',
        listeningStatsBoxName,
      ),
    ];
    return DataManagementSnapshot(
      generatedAt: DateTime.now(),
      scopes: List.unmodifiable(scopes),
    );
  }

  Future<int> clearImageCache() async {
    final before = PaintingBinding.instance.imageCache.currentSize;
    await CachedNetworkImageProvider.defaultCacheManager.emptyCache();
    final cache = PaintingBinding.instance.imageCache;
    cache.clear();
    cache.clearLiveImages();
    return before;
  }

  Future<int> clearLyricsCache() => _clearOpenBox(lyricsBoxName);
  Future<int> clearDiagnostics() => _clearOpenBox(diagnosticsBoxName);
  Future<int> clearRecentSearches() => _clearOpenBox(recentSearchesBoxName);
  Future<int> clearListeningHistory() => _clearOpenBox(historyBoxName);
  Future<int> clearListeningStats() => _clearOpenBox(listeningStatsBoxName);

  /// Destructive library APIs are deliberately explicit and are not included
  /// in any cache/activity clearing operation or exposed by the management UI.
  Future<int> clearFavorites() => _clearOpenBox('favorites');
  Future<int> clearPlaylists() => _clearOpenBox('playlists');

  Future<int> _clearOpenBox(String name) async {
    final box = _requireOpenBox(name);
    final removed = box.length;
    await box.clear();
    return removed;
  }

  Future<DataScopeStats> _inspectImageCache() async {
    int bytes = 0;
    try {
      final temporaryDirectory = await getTemporaryDirectory();
      bytes = await _cachedImageBytes(temporaryDirectory);
    } on FileSystemException {
      // Cache size is approximate and may change while being scanned.
    }
    return DataScopeStats(
      scope: ManagedDataScope.imageCache,
      label: 'Artwork cache',
      isAvailable: true,
      entryCount: PaintingBinding.instance.imageCache.currentSize,
      approximateBytes: bytes,
    );
  }

  Future<DataScopeStats> _inspectBox(
    ManagedDataScope scope,
    String label,
    String boxName,
  ) async {
    if (!Hive.isBoxOpen(boxName)) {
      return DataScopeStats(
        scope: scope,
        label: label,
        isAvailable: false,
      );
    }
    final box = _requireOpenBox(boxName);
    return DataScopeStats(
      scope: scope,
      label: label,
      isAvailable: true,
      entryCount: box.length,
      approximateBytes: await _boxBytes(box),
    );
  }

  BoxBase _requireOpenBox(String name) {
    if (!Hive.isBoxOpen(name)) {
      throw StateError('The $name Hive box is not open.');
    }
    return switch (name) {
      recentSearchesBoxName => Hive.box<String>(name),
      historyBoxName || 'favorites' || 'queue' => Hive.box<Track>(name),
      'playlists' => Hive.box<Playlist>(name),
      _ => Hive.box<dynamic>(name),
    };
  }

  Future<int> _boxBytes(BoxBase box) async {
    final path = box.path;
    if (path == null) return 0;
    try {
      return await File(path).length();
    } on FileSystemException {
      return 0;
    }
  }

  Future<int> _cachedImageBytes(Directory temporaryDirectory) async {
    if (!await temporaryDirectory.exists()) return 0;
    var bytes = 0;
    await for (final entity in temporaryDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File || !_isCachedImagePath(entity.path)) continue;
      try {
        bytes += await entity.length();
      } on FileSystemException {
        // A cache file can disappear during a scan; skip it safely.
      }
    }
    return bytes;
  }

  bool _isCachedImagePath(String path) {
    final normalized = path.toLowerCase();
    return normalized.contains('libcachedimagedata') ||
        normalized.contains('cached_network_image');
  }
}
