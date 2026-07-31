import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../services/listening_stats_service.dart';
import '../../widgets/track_artwork.dart';

/// Local-only listening insights and a shareable MewSify Wrapped card.
class StatisticsScreen extends StatefulWidget {
  const StatisticsScreen({
    required this.service,
    super.key,
  });

  final ListeningStatsService service;

  @override
  State<StatisticsScreen> createState() => _StatisticsScreenState();
}

class _StatisticsScreenState extends State<StatisticsScreen> {
  final GlobalKey _shareCardKey = GlobalKey();
  StatisticsPeriod _period = StatisticsPeriod.week;
  bool _sharing = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Listening statistics'),
        actions: <Widget>[
          IconButton(
            tooltip: 'Clear statistics',
            onPressed: _confirmClear,
            icon: const Icon(Icons.delete_outline_rounded),
          ),
          IconButton(
            tooltip: 'Share as image',
            onPressed: _sharing ? null : _share,
            icon: _sharing
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.ios_share_rounded),
          ),
        ],
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: widget.service.listenable,
        builder: (context, _, __) {
          try {
            final snapshot = widget.service.snapshot(_period);
            return _StatisticsBody(
              snapshot: snapshot,
              period: _period,
              shareCardKey: _shareCardKey,
              warning: widget.service.lastError,
              onRefresh: _flushRefresh,
              onPeriodChanged: (period) => setState(() => _period = period),
            );
          } catch (error) {
            return _ErrorState(error: error, onRetry: _refresh);
          }
        },
      ),
    );
  }

  void _refresh() => setState(() {});

  Future<void> _flushRefresh() async {
    await widget.service.flush();
    if (mounted) setState(() {});
  }

  Future<void> _share() async {
    final snapshot = widget.service.snapshot(_period);
    if (snapshot.isEmpty) {
      _showMessage('Listen to something before sharing your stats.');
      return;
    }

    File? temporaryFile;
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    setState(() => _sharing = true);
    try {
      await WidgetsBinding.instance.endOfFrame;
      final renderObject = _shareCardKey.currentContext?.findRenderObject();
      if (renderObject is! RenderRepaintBoundary) {
        throw StateError('The statistics card is not ready yet.');
      }
      final pixelRatio = _safeScreenshotPixelRatio(
        renderObject.size,
        devicePixelRatio,
      );
      final image = await renderObject.toImage(pixelRatio: pixelRatio);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (bytes == null) throw StateError('Could not encode statistics image.');

      final directory = await getTemporaryDirectory();
      temporaryFile = File(
        '${directory.path}/mewsify-${_period.name}-stats-'
        '${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await temporaryFile.writeAsBytes(
        bytes.buffer.asUint8List(),
        flush: true,
      );

      final origin =
          renderObject.localToGlobal(Offset.zero) & renderObject.size;
      await SharePlus.instance.share(
        ShareParams(
          files: <XFile>[XFile(temporaryFile.path)],
          text:
              'My ${_periodLabel(_period).toLowerCase()} listening on MewSify',
          subject: 'My MewSify listening statistics',
          sharePositionOrigin: origin,
        ),
      );
    } catch (error) {
      _showMessage('Could not share statistics: $error');
    } finally {
      if (temporaryFile != null) {
        try {
          if (await temporaryFile.exists()) await temporaryFile.delete();
        } catch (_) {
          // Temporary-file cleanup must not hide the share result.
        }
      }
      if (mounted) setState(() => _sharing = false);
    }
  }

  Future<void> _confirmClear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear listening statistics?'),
        content: const Text(
          'This permanently removes local listening time and play counts. '
          'It will not affect playback or your library.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.service.clear();
    if (mounted) _showMessage('Listening statistics cleared.');
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

class _StatisticsBody extends StatelessWidget {
  const _StatisticsBody({
    required this.snapshot,
    required this.period,
    required this.shareCardKey,
    required this.onPeriodChanged,
    required this.onRefresh,
    this.warning,
  });

  final ListeningStatsSnapshot snapshot;
  final StatisticsPeriod period;
  final GlobalKey shareCardKey;
  final ValueChanged<StatisticsPeriod> onPeriodChanged;
  final Future<void> Function() onRefresh;
  final Object? warning;

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: onRefresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
        children: <Widget>[
          _PeriodPicker(selected: period, onChanged: onPeriodChanged),
          const SizedBox(height: 20),
          RepaintBoundary(
            key: shareCardKey,
            child: _WrappedCard(snapshot: snapshot),
          ),
          if (warning != null) ...<Widget>[
            const SizedBox(height: 12),
            const _WarningBanner(
              message: 'Some statistics updates could not be saved.',
            ),
          ],
          const SizedBox(height: 24),
          if (snapshot.isEmpty)
            const _EmptyState()
          else ...<Widget>[
            const _SectionHeading(
              title: 'Top tracks',
              icon: Icons.music_note_rounded,
            ),
            const SizedBox(height: 10),
            for (var index = 0; index < snapshot.topTracks.length; index++)
              _TrackRow(
                rank: index + 1,
                track: snapshot.topTracks[index],
              ),
            const SizedBox(height: 22),
            const _SectionHeading(
              title: 'Top artists',
              icon: Icons.people_alt_rounded,
            ),
            const SizedBox(height: 12),
            _ArtistList(artists: snapshot.topArtists),
          ],
        ],
      ),
    );
  }
}

class _PeriodPicker extends StatelessWidget {
  const _PeriodPicker({required this.selected, required this.onChanged});

  final StatisticsPeriod selected;
  final ValueChanged<StatisticsPeriod> onChanged;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: StatisticsPeriod.values.map((period) {
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              label: Text(_periodLabel(period)),
              selected: selected == period,
              onSelected: (_) => onChanged(period),
            ),
          );
        }).toList(growable: false),
      ),
    );
  }
}

class _WrappedCard extends StatelessWidget {
  const _WrappedCard({required this.snapshot});

  final ListeningStatsSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow = constraints.maxWidth < 340 || textScale > 1.35;
        return ClipRRect(
          borderRadius: BorderRadius.circular(28),
          child: Container(
            constraints: const BoxConstraints(minHeight: 330),
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  scheme.primary,
                  Color.lerp(
                    scheme.primary,
                    Colors.deepPurpleAccent,
                    0.58,
                  )!,
                  const Color(0xFF111114),
                ],
                stops: const <double>[0, 0.56, 1],
              ),
            ),
            child: Stack(
              children: <Widget>[
                Positioned(
                  right: -38,
                  top: -45,
                  child: _GlowCircle(
                    size: 170,
                    color: Colors.white.withValues(alpha: 0.12),
                  ),
                ),
                Positioned(
                  left: -65,
                  bottom: -75,
                  child: _GlowCircle(
                    size: 190,
                    color: Colors.black.withValues(alpha: 0.16),
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: <Widget>[
                        Expanded(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Container(
                                  width: 38,
                                  height: 38,
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.18),
                                    shape: BoxShape.circle,
                                  ),
                                  child: const Icon(
                                    Icons.graphic_eq_rounded,
                                    color: Colors.white,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                const Text(
                                  'MewSify',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 20,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: -0.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Text(
                            _periodLabel(snapshot.period).toUpperCase(),
                            textAlign: TextAlign.end,
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.78),
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: textScale > 1.35 ? 36 : 52),
                    SizedBox(
                      width: double.infinity,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          _formatHeroDuration(snapshot.listeningTime),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 44,
                            height: 0.95,
                            fontWeight: FontWeight.w900,
                            letterSpacing: -2,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 7),
                    Text(
                      'of real listening time',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.82),
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 24),
                    if (narrow)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          _WrappedMetric(
                            value: '${snapshot.qualifiedPlays}',
                            label: 'qualified plays',
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Divider(
                              height: 1,
                              color: Colors.white.withValues(alpha: 0.2),
                            ),
                          ),
                          _WrappedMetric(
                            value: '${snapshot.uniqueTracks}',
                            label: 'unique tracks',
                          ),
                        ],
                      )
                    else
                      IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Expanded(
                              child: _WrappedMetric(
                                value: '${snapshot.qualifiedPlays}',
                                label: 'qualified plays',
                              ),
                            ),
                            VerticalDivider(
                              width: 1,
                              color: Colors.white.withValues(alpha: 0.2),
                            ),
                            Expanded(
                              child: _WrappedMetric(
                                value: '${snapshot.uniqueTracks}',
                                label: 'unique tracks',
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (snapshot.topTracks.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 22),
                      Text(
                        '#1  ${snapshot.topTracks.first.title}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                      Text(
                        snapshot.topTracks.first.artist,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.7),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _GlowCircle extends StatelessWidget {
  const _GlowCircle({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}

class _WrappedMetric extends StatelessWidget {
  const _WrappedMetric({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: double.infinity,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                value,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 24,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
          ),
          Text(
            label,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.72),
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, required this.icon});

  final String title;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Row(
        children: <Widget>[
          Icon(icon, size: 21, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Text(
            title,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
          ),
        ],
      );
}

class _TrackRow extends StatelessWidget {
  const _TrackRow({required this.rank, required this.track});

  final int rank;
  final ListeningTrackStats track;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: <Widget>[
              SizedBox(
                width: 28,
                child: Text(
                  '$rank',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: rank <= 3 ? scheme.primary : scheme.onSurfaceVariant,
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _Artwork(url: track.artworkUrl, size: 52),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(
                    _formatCompactDuration(track.listeningTime),
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  Text(
                    '${track.plays} play${track.plays == 1 ? '' : 's'}',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ArtistList extends StatelessWidget {
  const _ArtistList({required this.artists});

  final List<ListeningArtistStats> artists;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 146,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: artists.length,
        separatorBuilder: (_, __) => const SizedBox(width: 12),
        itemBuilder: (context, index) {
          final artist = artists[index];
          return SizedBox(
            width: 104,
            child: Column(
              children: <Widget>[
                Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    ClipOval(
                      child: _Artwork(url: artist.artworkUrl, size: 84),
                    ),
                    Positioned(
                      left: -3,
                      top: -3,
                      child: CircleAvatar(
                        radius: 13,
                        backgroundColor: Theme.of(context).colorScheme.primary,
                        child: Text(
                          '${index + 1}',
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.onPrimary,
                            fontSize: 11,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  artist.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700),
                ),
                Text(
                  _formatCompactDuration(artist.listeningTime),
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Artwork extends StatelessWidget {
  const _Artwork({required this.url, required this.size});

  final String url;
  final double size;

  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      width: size,
      height: size,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(Icons.music_note_rounded, size: size * 0.42),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(11),
      child: url.isEmpty
          ? fallback
          : TrackArtwork(
              url: url,
              width: size,
              height: size,
              borderRadius: BorderRadius.circular(11),
            ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
      child: Column(
        children: <Widget>[
          Icon(Icons.headphones_rounded, size: 58, color: scheme.primary),
          const SizedBox(height: 14),
          const Text(
            'Your listening story starts here',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 7),
          Text(
            'Play a track and MewSify will privately count real listening '
            'time on this device. Seeks do not inflate your totals.',
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.onSurfaceVariant, height: 1.4),
          ),
        ],
      ),
    );
  }
}

class _WarningBanner extends StatelessWidget {
  const _WarningBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Material(
        color: Theme.of(context).colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.warning_amber_rounded,
                color: Theme.of(context).colorScheme.onErrorContainer,
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(message)),
            ],
          ),
        ),
      );
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.query_stats_rounded,
                size: 58,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 14),
              const Text(
                'Statistics are unavailable',
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 7),
              Text(
                '$error',
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 18),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Try again'),
              ),
            ],
          ),
        ),
      );
}

double _safeScreenshotPixelRatio(Size size, double devicePixelRatio) {
  const maximumRasterBytes = 24 * 1024 * 1024;
  const bytesPerPixel = 4;
  const maximumDimension = 4096.0;
  final logicalPixels = math.max(1.0, size.width * size.height);
  final memoryLimitedRatio =
      math.sqrt((maximumRasterBytes / bytesPerPixel) / logicalPixels);
  final longestSide = math.max(1.0, math.max(size.width, size.height));
  final dimensionLimitedRatio = maximumDimension / longestSide;
  final preferredRatio = devicePixelRatio.clamp(1.0, 2.0).toDouble();
  return math.min(
    preferredRatio,
    math.min(memoryLimitedRatio, dimensionLimitedRatio),
  );
}

String _periodLabel(StatisticsPeriod period) => switch (period) {
      StatisticsPeriod.day => 'Today',
      StatisticsPeriod.week => 'This week',
      StatisticsPeriod.month => 'This month',
      StatisticsPeriod.all => 'All time',
    };

String _formatHeroDuration(Duration duration) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  if (hours > 0) return '$hours h ${minutes.toString().padLeft(2, '0')} min';
  if (duration.inMinutes > 0) return '${duration.inMinutes} min';
  return '${duration.inSeconds} sec';
}

String _formatCompactDuration(Duration duration) {
  if (duration.inHours > 0) {
    final minutes = duration.inMinutes.remainder(60);
    return '${duration.inHours}h ${minutes}m';
  }
  if (duration.inMinutes > 0) return '${duration.inMinutes}m';
  return '${duration.inSeconds}s';
}
