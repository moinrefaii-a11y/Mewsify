import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../services/lyrics_service.dart';

class LyricsSheet extends ConsumerStatefulWidget {
  const LyricsSheet({super.key});

  @override
  ConsumerState<LyricsSheet> createState() => _LyricsSheetState();
}

class _LyricsSheetState extends ConsumerState<LyricsSheet> {
  late final LyricsService _service = LyricsService();
  String? _requestFingerprint;
  Track? _requestedTrack;
  Future<LyricsDocument?>? _request;

  @override
  void dispose() {
    _service.close();
    super.dispose();
  }

  void _ensureRequest(Track track) {
    final fingerprint = <Object?>[
      track.id,
      track.title,
      track.artist,
      track.album,
      track.duration.inSeconds,
    ].join('|');
    if (_requestFingerprint == fingerprint) return;
    _requestFingerprint = fingerprint;
    _requestedTrack = track;
    _request = _fetch(track);
  }

  Future<LyricsDocument?> _fetch(Track track, {bool refresh = false}) {
    return _service.fetch(
      artistName: track.artist,
      trackName: track.title,
      albumName: track.album,
      duration: track.duration,
      forceRefresh: refresh,
    );
  }

  void _retry() {
    final track = _requestedTrack;
    if (track == null) return;
    setState(() => _request = _fetch(track, refresh: true));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final trackAsync = ref.watch(currentTrackProvider);
    final track = trackAsync.valueOrNull;
    if (track != null) _ensureRequest(track);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      minChildSize: 0.45,
      maxChildSize: 0.96,
      builder: (context, scrollController) {
        return DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            children: [
              const SizedBox(height: 10),
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.onSurface.withValues(alpha: 0.24),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
                child: Row(
                  children: [
                    Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer,
                        borderRadius: BorderRadius.circular(13),
                      ),
                      child: Icon(
                        Icons.lyrics_rounded,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Lyrics',
                            style: TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          if (track != null)
                            Text(
                              '${track.title} · ${track.artist}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurface.withValues(alpha: 0.58),
                              ),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close lyrics',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: scheme.outlineVariant),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 7,
                ),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Lyrics searches send track details to LRCLIB over the '
                    'internet.',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                  ),
                ),
              ),
              Divider(height: 1, color: scheme.outlineVariant),
              Expanded(
                child: _buildBody(trackAsync, scrollController),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBody(
    AsyncValue<Track?> trackAsync,
    ScrollController scrollController,
  ) {
    if (trackAsync.hasError && trackAsync.valueOrNull == null) {
      return _MessageList(
        controller: scrollController,
        icon: Icons.music_off_rounded,
        title: 'Player unavailable',
        message: 'Start a song and try opening lyrics again.',
      );
    }
    final track = trackAsync.valueOrNull;
    if (track == null) {
      return _MessageList(
        controller: scrollController,
        loading: trackAsync.isLoading,
        icon: Icons.queue_music_rounded,
        title: trackAsync.isLoading
            ? 'Finding the current song…'
            : 'No song playing',
        message: 'Play a song to see its lyrics here.',
      );
    }

    return FutureBuilder<LyricsDocument?>(
      future: _request,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return _MessageList(
            controller: scrollController,
            loading: true,
            icon: Icons.lyrics_outlined,
            title: 'Looking for lyrics…',
            message: 'Checking synced and plain lyrics for this track.',
          );
        }
        if (snapshot.hasError) {
          return _MessageList(
            controller: scrollController,
            icon: Icons.cloud_off_rounded,
            title: 'Lyrics could not be loaded',
            message: snapshot.error.toString(),
            actionLabel: 'Retry',
            onAction: _retry,
          );
        }
        final document = snapshot.data;
        if (document == null) {
          return _MessageList(
            controller: scrollController,
            icon: Icons.search_off_rounded,
            title: 'No lyrics found',
            message:
                'Lyrics are not available for this version of the song yet.',
            actionLabel: 'Check again',
            onAction: _retry,
          );
        }
        if (document.hasSyncedLyrics) {
          return _SyncedLyricsView(
            key: ValueKey(track.id),
            lines: document.lines,
            controller: scrollController,
          );
        }
        if (document.hasPlainLyrics) {
          return _PlainLyricsView(
            controller: scrollController,
            text: document.plainText!,
          );
        }
        return _MessageList(
          controller: scrollController,
          icon: Icons.search_off_rounded,
          title: 'No lyrics found',
          message: 'Lyrics are not available for this track yet.',
        );
      },
    );
  }
}

class _SyncedLyricsView extends ConsumerStatefulWidget {
  const _SyncedLyricsView({
    super.key,
    required this.lines,
    required this.controller,
  });

  final List<LyricsLine> lines;
  final ScrollController controller;

  @override
  ConsumerState<_SyncedLyricsView> createState() => _SyncedLyricsViewState();
}

class _SyncedLyricsViewState extends ConsumerState<_SyncedLyricsView> {
  late List<GlobalKey> _lineKeys;
  int _lastActiveIndex = -1;
  bool _followPlayback = true;

  @override
  void initState() {
    super.initState();
    _lineKeys = List<GlobalKey>.generate(
      widget.lines.length,
      (_) => GlobalKey(),
    );
  }

  @override
  void didUpdateWidget(covariant _SyncedLyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.lines, widget.lines)) {
      _lineKeys = List<GlobalKey>.generate(
        widget.lines.length,
        (_) => GlobalKey(),
      );
      _lastActiveIndex = -1;
      _followPlayback = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    final position =
        ref.watch(progressProvider).valueOrNull?.position ?? Duration.zero;
    final activeIndex = _activeLineAt(position);
    if (activeIndex != _lastActiveIndex) {
      _lastActiveIndex = activeIndex;
      if (_followPlayback && activeIndex >= 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollTo(activeIndex);
        });
      }
    }

    final scheme = Theme.of(context).colorScheme;
    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification is ScrollStartNotification &&
                notification.dragDetails != null &&
                _followPlayback) {
              setState(() => _followPlayback = false);
            }
            return false;
          },
          child: SingleChildScrollView(
            controller: widget.controller,
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 100),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: List<Widget>.generate(widget.lines.length, (index) {
                final line = widget.lines[index];
                final active = index == activeIndex;
                return Semantics(
                  key: _lineKeys[index],
                  button: true,
                  selected: active,
                  label: '${_formatTime(line.timestamp)}, ${line.text}',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () {
                      ref.read(audioHandlerProvider).seek(line.timestamp);
                      setState(() => _followPlayback = true);
                      _scrollTo(index);
                    },
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOut,
                      constraints: const BoxConstraints(minHeight: 64),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: active
                            ? scheme.primaryContainer.withValues(alpha: 0.72)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      alignment: Alignment.centerLeft,
                      child: AnimatedDefaultTextStyle(
                        duration: const Duration(milliseconds: 220),
                        curve: Curves.easeOut,
                        style: TextStyle(
                          color: active
                              ? scheme.onPrimaryContainer
                              : scheme.onSurface.withValues(alpha: 0.52),
                          fontSize: active ? 21 : 18,
                          height: 1.18,
                          fontWeight:
                              active ? FontWeight.w800 : FontWeight.w600,
                          letterSpacing: active ? -0.25 : 0,
                        ),
                        child: Text(line.text),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
        Positioned(
          right: 16,
          bottom: 18,
          child: IgnorePointer(
            ignoring: _followPlayback,
            child: AnimatedScale(
              duration: const Duration(milliseconds: 180),
              scale: _followPlayback ? 0.85 : 1,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 180),
                opacity: _followPlayback ? 0 : 1,
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    setState(() => _followPlayback = true);
                    if (activeIndex >= 0) _scrollTo(activeIndex);
                  },
                  icon: const Icon(Icons.my_location_rounded, size: 18),
                  label: const Text('Recenter'),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  int _activeLineAt(Duration position) {
    var low = 0;
    var high = widget.lines.length - 1;
    var result = -1;
    while (low <= high) {
      final middle = (low + high) >> 1;
      if (widget.lines[middle].timestamp <= position) {
        result = middle;
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return result;
  }

  void _scrollTo(int index) {
    if (index < 0 || index >= _lineKeys.length) return;
    final lineContext = _lineKeys[index].currentContext;
    if (lineContext == null) return;
    final disableAnimations =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    Scrollable.ensureVisible(
      lineContext,
      alignment: 0.38,
      duration:
          disableAnimations ? Duration.zero : const Duration(milliseconds: 430),
      curve: Curves.easeOutCubic,
    );
  }

  String _formatTime(Duration duration) {
    final minutes = duration.inMinutes;
    final seconds = duration.inSeconds.remainder(60);
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}

class _PlainLyricsView extends StatelessWidget {
  const _PlainLyricsView({required this.controller, required this.text});

  final ScrollController controller;
  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 56),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.article_outlined,
                size: 16,
                color: scheme.primary,
              ),
              const SizedBox(width: 7),
              Text(
                'PLAIN LYRICS',
                style: TextStyle(
                  color: scheme.primary,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          SelectableText(
            text,
            style: TextStyle(
              color: scheme.onSurface.withValues(alpha: 0.88),
              fontSize: 19,
              height: 1.65,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _MessageList extends StatelessWidget {
  const _MessageList({
    required this.controller,
    required this.icon,
    required this.title,
    required this.message,
    this.loading = false,
    this.actionLabel,
    this.onAction,
  });

  final ScrollController controller;
  final IconData icon;
  final String title;
  final String message;
  final bool loading;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CustomScrollView(
      controller: controller,
      slivers: [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(36),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      shape: BoxShape.circle,
                    ),
                    child: loading
                        ? Padding(
                            padding: const EdgeInsets.all(24),
                            child: CircularProgressIndicator(
                              strokeWidth: 3,
                              color: scheme.primary,
                            ),
                          )
                        : Icon(
                            icon,
                            size: 34,
                            color: scheme.onSurfaceVariant,
                          ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    message,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: scheme.onSurface.withValues(alpha: 0.58),
                      fontSize: 14,
                      height: 1.4,
                    ),
                  ),
                  if (actionLabel != null && onAction != null) ...[
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: onAction,
                      icon: const Icon(Icons.refresh_rounded, size: 19),
                      label: Text(actionLabel!),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
