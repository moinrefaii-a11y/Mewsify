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
      barrierDismissible: false,
      builder: (_) => UpdateSheet(info: info),
    );
  }

  static String _dismissalPair(UpdateInfo info) =>
      '${info.currentVersion}->${info.version}';

  static Future<void> dismiss(UpdateInfo info) async {
    final box = Hive.box('settings');
    await box.put('dismissedUpdatePair', _dismissalPair(info));
  }

  static bool isDismissed(UpdateInfo info) {
    if (!Hive.isBoxOpen('settings')) return false;
    return Hive.box('settings').get('dismissedUpdatePair') ==
        _dismissalPair(info);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final accent = scheme.primary;
    final accent2 = Color.lerp(accent, Colors.tealAccent, 0.5)!;
    final notes = _cleanNotes(info.notes);

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      clipBehavior: Clip.antiAlias,
      backgroundColor: scheme.surface,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // --- Gradient header banner ---
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(22, 26, 22, 22),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [accent, accent2],
                ),
              ),
              child: Column(
                children: [
                  Container(
                    width: 58,
                    height: 58,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.35),
                      ),
                    ),
                    child: const Icon(Icons.rocket_launch_rounded,
                        color: Colors.white, size: 30),
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'Update available',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 8),
                  // Version pill: current → new.
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'v${info.currentVersion}',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.white.withValues(alpha: 0.7),
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 6),
                          child: Icon(Icons.arrow_forward_rounded,
                              size: 13, color: Colors.white),
                        ),
                        Text(
                          'v${info.version}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            // --- Release notes ("What's new") ---
            if (notes.isNotEmpty)
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(22, 18, 22, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "WHAT'S NEW",
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.2,
                          color: accent,
                        ),
                      ),
                      const SizedBox(height: 10),
                      ..._noteLines(notes).map(
                        (line) => Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding:
                                    const EdgeInsets.only(top: 6, right: 10),
                                child: Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color: accent,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: Text(
                                  line,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    height: 1.35,
                                    color: scheme.onSurface
                                        .withValues(alpha: 0.85),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

            // --- Actions ---
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 14, 22, 18),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () async {
                        await dismiss(info);
                        if (context.mounted) Navigator.pop(context);
                      },
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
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
                        minimumSize: const Size.fromHeight(48),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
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
            ),
          ],
        ),
      ),
    );
  }

  /// Tidy raw GitHub release notes: strip markdown headings / bullets so
  /// we can render our own styled bullet list, and drop the auto-generated
  /// "Full Changelog" footer GitHub appends.
  String _cleanNotes(String raw) {
    return raw
        .split('\n')
        .where((l) => !l.toLowerCase().contains('full changelog'))
        .join('\n')
        .trim();
  }

  /// Break notes into individual bullet lines. Handles both real bullet
  /// lists ("- foo") and plain paragraphs (one bullet per non-empty line).
  List<String> _noteLines(String notes) {
    return notes
        .split('\n')
        .map((l) => l.replaceFirst(RegExp(r'^\s*[-*•#]+\s*'), '').trim())
        .where((l) => l.isNotEmpty)
        .take(8)
        .toList();
  }
}
