import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

/// Checks GitHub Releases for a newer version and returns the metadata
/// so the UI can offer an in-app "Update available" banner. Sideloaded
/// APKs don't get Play Store auto-update — this is our replacement.
class UpdateService {
  static const _api =
      'https://api.github.com/repos/moinrefaii-a11y/Mewsify/releases/latest';

  Future<UpdateInfo?> check() async {
    try {
      final res = await http.get(
        Uri.parse(_api),
        headers: const {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'MewSify-Android-Updater',
          'X-GitHub-Api-Version': '2022-11-28',
        },
      ).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) {
        throw UpdateCheckException(
          'GitHub Releases returned HTTP ${res.statusCode}.',
        );
      }
      final decoded = json.decode(res.body);
      if (decoded is! Map) {
        throw const UpdateCheckException('GitHub returned invalid data.');
      }
      final data = Map<String, dynamic>.from(decoded);
      final tag = (data['tag_name'] as String?)
              ?.replaceFirst(RegExp(r'^v', caseSensitive: false), '') ??
          '';
      if (tag.isEmpty) {
        throw const UpdateCheckException('Release tag is missing.');
      }

      final info = await PackageInfo.fromPlatform();
      final current = info.version;
      if (!_isNewer(tag, current)) return null;

      String? apkUrl;
      final assets = data['assets'];
      if (assets is List) {
        for (final rawAsset in assets) {
          if (rawAsset is! Map) continue;
          final asset = Map<String, dynamic>.from(rawAsset);
          final name = asset['name']?.toString() ?? '';
          if (name.toLowerCase().endsWith('.apk')) {
            apkUrl = asset['browser_download_url']?.toString();
            break;
          }
        }
      }

      return UpdateInfo(
        version: tag,
        currentVersion: current,
        notes: (data['body'] as String?) ?? '',
        pageUrl: (data['html_url'] as String?) ??
            'https://github.com/moinrefaii-a11y/Mewsify/releases/latest',
        apkUrl: apkUrl,
      );
    } on UpdateCheckException {
      rethrow;
    } catch (error) {
      debugPrint('[Update] check failed: $error');
      throw UpdateCheckException('Could not check for updates: $error');
    }
  }

  /// Semantic-version-lite comparison. Handles "0.2.1" vs "0.2.0" and
  /// falls through gracefully for anything unusual.
  bool _isNewer(String latest, String current) {
    final l = _parts(latest);
    final c = _parts(current);
    for (var i = 0; i < 3; i++) {
      final a = i < l.length ? l[i] : 0;
      final b = i < c.length ? c[i] : 0;
      if (a > b) return true;
      if (a < b) return false;
    }
    return false;
  }

  List<int> _parts(String v) =>
      v.split(RegExp(r'[.+\-]')).map(int.tryParse).whereType<int>().toList();
}

class UpdateCheckException implements Exception {
  const UpdateCheckException(this.message);

  final String message;

  @override
  String toString() => message;
}

class UpdateInfo {
  final String version;
  final String currentVersion;
  final String notes;
  final String pageUrl;
  final String? apkUrl;
  const UpdateInfo({
    required this.version,
    required this.currentVersion,
    required this.notes,
    required this.pageUrl,
    this.apkUrl,
  });
}
