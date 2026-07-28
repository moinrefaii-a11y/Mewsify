import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/update_service.dart';

/// Compact centered dialog that surfaces a new release. We remember
/// which version the user dismissed in Hive so we don't nag them for
/// the same version on every launch.
class UpdateSheet extends StatelessWidget {
  final UpdateInfo info;
  const UpdateSheet({super.key, required this.info});

  static Future<void> show(BuildContext context, UpdateInfo info) {
    return showDialog(
      context: context,
      barrierDismissible: true,
      builder: (_) => UpdateSheet(info: info),
    );
  }

  static Future<void> dismissForVersion(String version) async {
    final box = Hive.box('settings');
    await box.put('dismissedUpdateVersion', version);
  }

  static bool isDismissed(String version) {
    if (!Hive.isBoxOpen('settings')) return false;
    return Hive.box('settings').get('dismissedUpdateVersion') == version;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: scheme.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 24, 22, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    scheme.primary,
                    Color.lerp(scheme.primary, Colors.tealAccent, 0.5)!,
                  ],
                ),
                borderRadius: BorderRadius.circular(14),
              ),
              child: const Icon(Icons.system_update_rounded,
                  color: Colors.white, size: 26),
            ),
            const SizedBox(height: 14),
            Text(
              'Update available',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'v${info.currentVersion} → v${info.version}',
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurface.withValues(alpha: 0.65),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () async {
                      await dismissForVersion(info.version);
                      if (context.mounted) Navigator.pop(context);
                    },
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(46),
                    ),
                    child: const Text('Later'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: const Text('Update now'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(46),
                    ),
                    onPressed: () async {
                      final target = info.apkUrl ?? info.pageUrl;
                      final uri = Uri.tryParse(target);
                      var launched = false;
                      if (uri != null) {
                        try {
                          launched = await launchUrl(uri,
                              mode: LaunchMode.externalApplication);
                        } catch (_) {
                          launched = false;
                        }
                      }
                      if (!context.mounted) return;
                      if (launched) {
                        Navigator.pop(context);
                      } else {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Could not open the download link'),
                          ),
                        );
                      }
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
