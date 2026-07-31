import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:hive/hive.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

enum DiagnosticLevel { info, warning, error }

/// A bounded, local-only diagnostic event store.
///
/// The supplied box must already be open. Nothing is uploaded automatically;
/// exporting and sharing only happen through explicit user actions.
class DiagnosticService {
  DiagnosticService(Box<dynamic> diagnostics) : _box = diagnostics {
    if (diagnostics.name != boxName) {
      throw ArgumentError.value(diagnostics.name, 'diagnostics', boxName);
    }
    _pendingWrite = _trimToLimit();
  }

  factory DiagnosticService.fromOpenBox() {
    if (!Hive.isBoxOpen(boxName)) {
      throw StateError('The $boxName Hive box must be opened first.');
    }
    return DiagnosticService(Hive.box<dynamic>(boxName));
  }

  static const boxName = 'diagnostics';
  static const maxEvents = 400;

  final Box<dynamic> _box;
  Future<void> _pendingWrite = Future<void>.value();

  int get count => _box.length;

  Future<void> info(
    String message, {
    String? source,
    Map<String, Object?> context = const {},
  }) =>
      record(DiagnosticLevel.info, message, source: source, context: context);

  Future<void> warning(
    String message, {
    String? source,
    Object? error,
    Map<String, Object?> context = const {},
  }) =>
      record(
        DiagnosticLevel.warning,
        message,
        source: source,
        error: error,
        context: context,
      );
  Future<void> error(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?> context = const {},
  }) =>
      record(
        DiagnosticLevel.error,
        message,
        source: source,
        error: error,
        stackTrace: stackTrace,
        context: context,
      );

  Future<void> record(
    DiagnosticLevel level,
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?> context = const {},
  }) {
    final event = <String, Object?>{
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'level': level.name,
      'message': _sanitizeString(message),
      if (source != null) 'source': _sanitizeString(source),
      if (error != null) 'error': _sanitizeString(error.toString()),
      if (stackTrace != null)
        'stackTrace': _sanitizeString(stackTrace.toString()),
      if (context.isNotEmpty) 'context': _sanitizeValue(context),
    };

    final operation = _pendingWrite.then((_) async {
      await _box.add(event);
      await _trimToLimit();
    });
    _pendingWrite = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _trimToLimit() async {
    final overflow = _box.length - maxEvents;
    if (overflow > 0) {
      await _box.deleteAll(_box.keys.take(overflow).toList(growable: false));
    }
  }

  Future<void> clear() async {
    await _pendingWrite;
    await _box.clear();
  }

  /// Writes a sanitized JSON document to the temporary directory.
  /// The caller must explicitly share or otherwise move the returned file.
  Future<File> exportJson() async {
    await _pendingWrite;
    final package = await PackageInfo.fromPlatform();
    final directory = await getTemporaryDirectory();
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final file = File('${directory.path}/mewsify-diagnostics-$stamp.json');
    final document = <String, Object?>{
      'application': package.appName,
      'package': package.packageName,
      'version': package.version,
      'buildNumber': package.buildNumber,
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'eventCount': _box.length,
      'events': _box.values.map(_sanitizeValue).toList(growable: false),
    };
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(document),
      flush: true,
    );
    return file;
  }

  /// Creates and opens the platform share sheet for an explicit export.
  Future<void> exportAndShare({Rect? sharePositionOrigin}) async {
    final file = await exportJson();
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'application/json')],
          subject: 'MewSify diagnostics',
          text: 'Local MewSify diagnostic export',
          sharePositionOrigin: sharePositionOrigin,
        ),
      );
    } finally {
      await _deleteBestEffort(file);
    }
  }

  static Future<void> _deleteBestEffort(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Temporary exports are cleaned up when possible.
    }
  }

  static Object? _sanitizeValue(Object? value, {String? key}) {
    if (key != null && _sensitiveKey.hasMatch(key)) {
      return '<redacted>';
    }
    if (value == null || value is num || value is bool) return value;
    if (value is DateTime) return value.toUtc().toIso8601String();
    if (value is Uri) {
      return '<url:${value.host.isEmpty ? 'redacted' : value.host}>';
    }
    if (value is String) return _sanitizeString(value);
    if (value is Map) {
      return value.map<String, Object?>((mapKey, mapValue) {
        final safeKey = _sanitizeString(mapKey.toString());
        return MapEntry(safeKey, _sanitizeValue(mapValue, key: safeKey));
      });
    }
    if (value is Iterable) {
      return value.map(_sanitizeValue).toList(growable: false);
    }
    return _sanitizeString(value.toString());
  }

  static String _sanitizeString(String input) {
    var value = input;
    value = value.replaceAllMapped(_url, (match) {
      final uri = Uri.tryParse(match.group(0)!);
      final host = uri?.host;
      return '<url:${host == null || host.isEmpty ? 'redacted' : host}>';
    });
    value = value.replaceAll(_windowsPath, '<path>');
    value = value.replaceAll(_unixPath, '<path>');
    value = value.replaceAll(_bearerToken, 'Bearer <redacted>');
    value = value.replaceAll(_jwt, '<redacted-token>');
    value = value.replaceAll(_longToken, '<redacted-token>');
    value = value.replaceAllMapped(
      _namedSecret,
      (match) => '${match.group(1)}=<redacted>',
    );
    value = value.replaceAllMapped(
      _namedVideoId,
      (match) => '${match.group(1)}=<redacted-video-id>',
    );
    value = value.replaceAll(_youtubeId, '<redacted-video-id>');
    value = value.replaceAll(_queryString, '?<redacted-query>');
    return value;
  }

  static final _sensitiveKey = RegExp(
    r'(authorization|cookie|password|secret|token|api.?key|video.?id|file.?path|url)',
    caseSensitive: false,
  );
  static final _url = RegExp(
    r'\b[A-Za-z][A-Za-z0-9+.-]*://[^\s\]\[\)\(<>"\x27]+',
  );
  static final _queryString = RegExp(r'\?[^\s#]+');
  static final _windowsPath = RegExp(r'\b[A-Za-z]:\\(?:[^\s\\]+\\)*[^\s]*');
  static final _unixPath = RegExp(
    r'(?<![A-Za-z0-9])/(?:Users|home|var|tmp|private|data|storage|sdcard|opt)/[^\s:]+',
  );
  static final _bearerToken = RegExp(
    r'Bearer\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );
  static final _jwt = RegExp(
    r'\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b',
  );
  static final _longToken = RegExp(
    r'(?<![A-Za-z0-9_])[A-Za-z0-9_+/=-]{24,}(?![A-Za-z0-9_])',
  );
  static final _namedSecret = RegExp(
    r'\b(authorization|cookie|password|secret|token|api[_-]?key)\s*[:=]\s*[^\s,;]+',
    caseSensitive: false,
  );
  static final _namedVideoId = RegExp(
    r'\b(video[_-]?id|videoId|v)\s*[:=]\s*[A-Za-z0-9_-]+',
    caseSensitive: false,
  );
  static final _youtubeId =
      RegExp(r'(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{11}(?![A-Za-z0-9_-])');
}
