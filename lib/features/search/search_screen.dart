import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

import '../../core/providers.dart';
import '../../data/models/track.dart';
import '../../data/sources/piped_source.dart';
import '../../data/sources/youtube_source.dart';
import '../../widgets/pressable.dart';
import '../../widgets/track_actions_sheet.dart';
import '../../widgets/track_artwork.dart';
import '../../widgets/track_tile.dart';
import '../artist/artist_screen.dart';

class SearchScreen extends ConsumerStatefulWidget {
  const SearchScreen({super.key});

  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen>
    with SingleTickerProviderStateMixin {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  Timer? _debounce;

  /// Result/loading/error state is keyed by normalized query + category.
  /// This prevents a result from an older query appearing in a new tab.
  final Map<String, List<Track>> _resultsByKey = {};
  final Set<String> _loadingKeys = {};
  final Map<String, String> _errorsByKey = {};
  final Map<String, int> _requestTokens = {};
  int _nextRequestToken = 0;

  /// Link imports can mutate playback state, so they use a global operation
  /// generation in addition to the per-search-key tokens above. Starting any
  /// new query invalidates an older import before it can commit its result.
  int _operationGeneration = 0;
  String? _activeImportKey;
  Future<void> _importCommitTail = Future<void>.value();
  bool _disposed = false;

  bool get _isAlive => !_disposed && mounted;

  int _beginOperation() {
    final generation = ++_operationGeneration;
    final staleImportKey = _activeImportKey;
    _activeImportKey = null;
    if (staleImportKey != null) _loadingKeys.remove(staleImportKey);
    return generation;
  }

  bool _isCurrentImport(int generation) =>
      _isAlive && generation == _operationGeneration;

  String _normalizedQuery(String value) =>
      value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  String _key(String query, SearchCategory category) =>
      '${_normalizedQuery(query)}|${category.name}';

  // --- Voice search state ----------------------------------------------
  final stt.SpeechToText _speech = stt.SpeechToText();
  bool _voiceReady = false;
  bool _listening = false;

  late final TabController _tabs = TabController(length: 4, vsync: this)
    ..addListener(_onTabChanged);

  /// Tab order matches Spotify / YouTube: All first, then specific filters.
  static const _tabCategories = [
    SearchCategory.all,
    SearchCategory.songs,
    SearchCategory.videos,
    SearchCategory.artists,
  ];

  Box<String> get _recentSearches => Hive.box<String>('recent_searches');

  List<String> _recentList() {
    final raw = _recentSearches.values.toList();
    return raw.reversed.take(10).toList();
  }

  Future<void> _saveRecent(String q) async {
    final query = q.trim();
    if (query.isEmpty || !_isAlive) return;
    final box = _recentSearches;
    // De-dupe: remove any existing match before pushing the new one to
    // the end so "most recently used" is always at the top.
    final keysToDelete = box
        .toMap()
        .entries
        .where((e) => e.value.toLowerCase() == query.toLowerCase())
        .map((e) => e.key)
        .toList();
    for (final k in keysToDelete) {
      await box.delete(k);
      if (!_isAlive) return;
    }
    await box.add(query);
    if (!_isAlive) return;
    // Cap at 25 entries.
    while (box.length > 25) {
      await box.deleteAt(0);
      if (!_isAlive) return;
    }
  }

  Future<void> _clearRecents() async {
    final box = _recentSearches;
    await box.clear();
    if (!mounted || !_isAlive) return;
    setState(() {});
  }

  void _onTabChanged() {
    if (!_isAlive || _tabs.indexIsChanging) return;
    final query = _controller.text.trim();
    if (query.isEmpty) return;
    final category = _tabCategories[_tabs.index];
    final key = _key(query, category);
    if (!_resultsByKey.containsKey(key) && !_loadingKeys.contains(key)) {
      unawaited(_runSearch(query, category: category));
    } else {
      setState(() {});
    }
  }

  void _onChanged(String value) {
    if (!_isAlive) return;
    _beginOperation();
    setState(() {});
    _debounce?.cancel();
    if (value.trim().isEmpty) return;
    _debounce = Timer(const Duration(milliseconds: 350), () {
      if (_isAlive) unawaited(_runSearch(value));
    });
  }

  Future<void> _submitSearch(String query) {
    _debounce?.cancel();
    return _runSearch(query);
  }

  Future<void> _runSearch(
    String query, {
    SearchCategory? category,
  }) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty || !_isAlive) return;
    final operationGeneration = _beginOperation();
    final parsed = YouTubeSource.parseUrl(cleanQuery);
    if (parsed != null) {
      await _import(
        parsed.$1,
        parsed.$2,
        cleanQuery,
        operationGeneration,
      );
      return;
    }

    final selected = category ?? _tabCategories[_tabs.index];
    final key = _key(cleanQuery, selected);
    final token = ++_nextRequestToken;
    final source = ref.read(youtubeSourceProvider);
    final diagnostics = ref.read(diagnosticServiceProvider);
    _requestTokens[key] = token;
    setState(() {
      _loadingKeys.add(key);
      _errorsByKey.remove(key);
    });

    try {
      var results = await source.search(cleanQuery, category: selected);
      if (!_isAlive || _requestTokens[key] != token) return;
      if (selected == SearchCategory.songs) {
        final songs = results
            .where(
                (track) => looksLikeASong(track, requireKnownDuration: false))
            .toList();
        if (songs.isNotEmpty) results = songs;
      }
      if (!_isAlive || _requestTokens[key] != token) return;
      _resultsByKey[key] = results;
      if (results.isNotEmpty) await _saveRecent(cleanQuery);
    } catch (_) {
      unawaited(
        diagnostics.warning(
          'Search request failed',
          source: 'search',
        ),
      );
      if (_isAlive && _requestTokens[key] == token) {
        _errorsByKey[key] = 'Could not load results. Check your connection.';
      }
    } finally {
      if (_isAlive && _requestTokens[key] == token) {
        setState(() => _loadingKeys.remove(key));
      }
    }
  }

  /// Serializing playback commits closes the remaining race where an older
  /// queue mutation has already started when a newer import finishes. The
  /// newer commit always runs after it and therefore remains authoritative.
  Future<bool> _commitImport(
    int generation,
    Future<void> Function() commit,
  ) async {
    final previousCommit = _importCommitTail;
    final completed = Completer<void>();
    _importCommitTail = completed.future;
    try {
      await previousCommit;
      if (!_isCurrentImport(generation)) return false;
      await commit();
      return _isCurrentImport(generation);
    } finally {
      completed.complete();
    }
  }

  Future<void> _import(
    String kind,
    String id,
    String query,
    int generation,
  ) async {
    if (!_isCurrentImport(generation)) return;
    final key = _key(query, SearchCategory.songs);
    final source = ref.read(youtubeSourceProvider);
    final audioHandler = ref.read(audioHandlerProvider);
    final library = ref.read(libraryProvider);
    final diagnostics = ref.read(diagnosticServiceProvider);
    _activeImportKey = key;
    setState(() {
      _loadingKeys.add(key);
      _errorsByKey.remove(key);
    });

    try {
      if (kind == 'playlist') {
        final tracks = await source.playlistTracks(id);
        if (!_isCurrentImport(generation)) return;
        if (tracks.isEmpty) throw StateError('Playlist unavailable');
        final committed = await _commitImport(
          generation,
          () async {
            if (!_isCurrentImport(generation)) return;
            await audioHandler.setQueue(tracks);
          },
        );
        if (!committed || !_isCurrentImport(generation)) return;
        _resultsByKey[key] = tracks;
        if (!mounted || !_isCurrentImport(generation)) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Loaded ${tracks.length} tracks from playlist'),
          ),
        );
      } else {
        final track = await source.getTrack(id);
        if (!_isCurrentImport(generation)) return;
        final committed = await _commitImport(generation, () async {
          if (!_isCurrentImport(generation)) return;
          await audioHandler.playWithAutoplay(track);
          if (!_isCurrentImport(generation)) return;
          await library.recordPlay(track);
        });
        if (!committed || !_isCurrentImport(generation)) return;
        _resultsByKey[key] = [track];
      }
      if (_isCurrentImport(generation)) _tabs.animateTo(1);
    } catch (_) {
      unawaited(
        diagnostics.warning(
          'Link import failed',
          source: 'search',
        ),
      );
      if (_isCurrentImport(generation)) {
        _errorsByKey[key] =
            'Could not import this YouTube link. Please try again.';
      }
    } finally {
      if (_isCurrentImport(generation)) {
        _activeImportKey = null;
        setState(() => _loadingKeys.remove(key));
      }
    }
  }

  Future<void> _toggleListening() async {
    if (!_isAlive) return;
    final diagnostics = ref.read(diagnosticServiceProvider);
    if (_listening) {
      await _speech.stop();
      if (_isAlive) setState(() => _listening = false);
      return;
    }
    if (!_voiceReady) {
      final ready = await _speech.initialize(
        onError: (_) {
          if (!_isAlive) return;
          unawaited(
            diagnostics.warning(
              'Voice search failed',
              source: 'search',
            ),
          );
          setState(() => _listening = false);
        },
        onStatus: (status) {
          if (!_isAlive) return;
          if (status == 'notListening' || status == 'done') {
            setState(() => _listening = false);
          }
        },
      );
      if (!_isAlive || !mounted) return;
      _voiceReady = ready;
      if (!_voiceReady) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Microphone permission needed for voice search'),
          ),
        );
        return;
      }
    }
    setState(() => _listening = true);
    try {
      await _speech.listen(
        onResult: (result) {
          if (!_isAlive) return;
          final words = result.recognizedWords;
          _controller.text = words;
          _onChanged(words);
          if (result.finalResult) unawaited(_submitSearch(words));
        },
        listenOptions: stt.SpeechListenOptions(
          listenFor: const Duration(seconds: 8),
          pauseFor: const Duration(seconds: 2),
        ),
      );
    } catch (_) {
      unawaited(
        diagnostics.warning(
          'Voice search failed',
          source: 'search',
        ),
      );
      if (_isAlive) {
        setState(() => _listening = false);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Voice search is unavailable right now')),
        );
      }
    }
  }

  Future<void> _pasteFromClipboard() async {
    if (!_isAlive) return;
    final diagnostics = ref.read(diagnosticServiceProvider);
    try {
      final data = await Clipboard.getData('text/plain');
      if (!_isAlive || !mounted) return;
      final text = data?.text;
      if (text == null || text.trim().isEmpty) return;
      _controller.text = text;
      _onChanged(text);
      if (_isAlive) await _submitSearch(text);
    } catch (_) {
      unawaited(
        diagnostics.warning(
          'Clipboard paste failed',
          source: 'search',
        ),
      );
      if (_isAlive) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not read the clipboard')),
        );
      }
    }
  }

  void _runSuggestion(String s) {
    if (!_isAlive) return;
    _controller.text = s;
    _focusNode.unfocus();
    _onChanged(s);
    unawaited(_submitSearch(s));
  }

  @override
  void dispose() {
    _disposed = true;
    _operationGeneration++;
    _debounce?.cancel();
    unawaited(_speech.stop());
    unawaited(_speech.cancel());
    _controller.dispose();
    _focusNode.dispose();
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasQuery = _controller.text.trim().isNotEmpty;
    final activeCategory = _tabCategories[_tabs.index];
    final activeKey = _key(_controller.text, activeCategory);
    final loading = hasQuery && _loadingKeys.contains(activeKey);

    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 20, 20, 12),
            child: Text(
              'Search',
              style: TextStyle(
                fontSize: 30,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.8,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: TextField(
              controller: _controller,
              focusNode: _focusNode,
              onChanged: _onChanged,
              onSubmitted: _submitSearch,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Search songs, videos, artists or paste a link',
                prefixIcon: const Icon(Icons.search_rounded),
                filled: true,
                fillColor: scheme.surfaceContainerHigh,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide(color: scheme.primary, width: 1.5),
                ),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: _listening ? 'Stop listening' : 'Voice search',
                      icon: Icon(
                        _listening ? Icons.mic : Icons.mic_none_outlined,
                        color: _listening ? scheme.primary : null,
                      ),
                      onPressed: _toggleListening,
                    ),
                    IconButton(
                      tooltip: 'Paste link',
                      icon: const Icon(Icons.content_paste_outlined),
                      onPressed: _pasteFromClipboard,
                    ),
                    if (hasQuery)
                      IconButton(
                        tooltip: 'Clear search',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () {
                          _controller.clear();
                          _onChanged('');
                        },
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (hasQuery)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: TabBar(
                controller: _tabs,
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                dividerColor: Colors.transparent,
                indicatorSize: TabBarIndicatorSize.tab,
                indicator: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular(999),
                ),
                labelColor: scheme.onPrimary,
                unselectedLabelColor: scheme.onSurface,
                labelStyle: const TextStyle(fontWeight: FontWeight.w700),
                splashBorderRadius: BorderRadius.circular(999),
                tabs: const [
                  Tab(height: 36, text: 'All'),
                  Tab(height: 36, text: 'Songs'),
                  Tab(height: 36, text: 'Videos'),
                  Tab(height: 36, text: 'Artists'),
                ],
              ),
            ),
          if (loading) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: hasQuery
                ? TabBarView(
                    controller: _tabs,
                    children: _tabCategories.map(_resultsList).toList(),
                  )
                : _suggestionsList(),
          ),
        ],
      ),
    );
  }

  Widget _resultsList(SearchCategory cat) {
    final query = _controller.text.trim();
    final key = _key(query, cat);
    final results = _resultsByKey[key] ?? const <Track>[];
    final loading = _loadingKeys.contains(key);
    final error = _errorsByKey[key];
    final hasCompletedRequest = _resultsByKey.containsKey(key);

    if (loading && results.isEmpty) return const _SearchSkeleton();
    if (error != null && results.isEmpty) {
      return _SearchError(
        message: error,
        onRetry: () => _runSearch(query, category: cat),
      );
    }
    if (!hasCompletedRequest) {
      return const Center(child: Text('Start typing to search'));
    }
    if (results.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            cat == SearchCategory.all ? 'No results' : 'No ${cat.name} found',
            style: TextStyle(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.5),
            ),
          ),
        ),
      );
    }

    if (cat == SearchCategory.artists) {
      return _ArtistsGrid(artists: results);
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: results.length,
      itemBuilder: (_, i) {
        final t = results[i];
        // Channel result — tap opens the artist page instead of playing.
        if (t.id.startsWith('ytch:')) {
          return _ChannelTile(
            channel: t,
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => ArtistScreen(
                artistName: t.title,
                seedThumbnail: t.thumbnailUrl,
                channelId: t.sourceVideoId, // encoded channel id
              ),
            )),
          );
        }
        return _SearchTrackTile(track: t);
      },
    );
  }

  Widget _suggestionsList() {
    return ValueListenableBuilder(
      valueListenable: _recentSearches.listenable(),
      builder: (_, __, ___) {
        final recents = _recentList();
        return ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
          children: [
            if (recents.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.only(bottom: 8, top: 8),
                child: Row(
                  children: [
                    Text(
                      'RECENT SEARCHES',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.4,
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.7),
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: _clearRecents,
                      child: const Text('Clear all'),
                    ),
                  ],
                ),
              ),
              for (final q in recents)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.history),
                  title: Text(q),
                  trailing: IconButton(
                    icon: const Icon(Icons.north_west, size: 18),
                    onPressed: () {
                      _controller.text = q;
                      _onChanged(q);
                    },
                  ),
                  onTap: () => _runSuggestion(q),
                ),
              const SizedBox(height: 16),
            ],
            Padding(
              padding: const EdgeInsets.only(bottom: 12, top: 8),
              child: Text(
                'BROWSE ALL',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.4,
                  color: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.7),
                ),
              ),
            ),
            // Spotify-style colourful category grid.
            GridView.count(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              crossAxisCount: 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 1.7,
              children: _browseCategories.map((c) {
                return _BrowseCard(
                  category: c,
                  onTap: () => _runSuggestion(c.query),
                );
              }).toList(),
            ),
          ],
        );
      },
    );
  }

  static const _browseCategories = <_BrowseCategory>[
    _BrowseCategory('Pop', Color(0xFFE91E63), 'top pop hits 2026'),
    _BrowseCategory('Hip-Hop', Color(0xFF7E57C2), 'hip hop hits 2026'),
    _BrowseCategory('Bollywood', Color(0xFFFF7043), 'bollywood new songs 2026'),
    _BrowseCategory('Lo-fi', Color(0xFF26A69A), 'lofi chill beats'),
    _BrowseCategory('Workout', Color(0xFFEF5350), 'workout gym music'),
    _BrowseCategory('Chill', Color(0xFF42A5F5), 'chill music playlist'),
    _BrowseCategory('Punjabi', Color(0xFFD81B60), 'punjabi hit songs'),
    _BrowseCategory('Tamil', Color(0xFFF4511E), 'tamil hit songs'),
    _BrowseCategory('Telugu', Color(0xFF5C6BC0), 'telugu hit songs'),
    _BrowseCategory('Rock', Color(0xFFFFA726), 'rock hits'),
    _BrowseCategory('R&B', Color(0xFFAB47BC), 'rnb soul hits'),
    _BrowseCategory('Party', Color(0xFF66BB6A), 'party dance hits 2026'),
  ];
}

/// Keeps current-track updates local to the matching result row instead of
/// rebuilding the complete Search screen and every tab body.
class _SearchTrackTile extends ConsumerWidget {
  final Track track;
  const _SearchTrackTile({required this.track});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isCurrent = ref.watch(
      currentTrackProvider.select(
        (value) => value.valueOrNull?.id == track.id,
      ),
    );
    return TrackTile(
      track: track,
      wide: true,
      isPlaying: isCurrent,
      onTap: () {
        ref.read(audioHandlerProvider).playWithAutoplay(track);
        ref.read(libraryProvider).recordPlay(track);
      },
      onMore: () => TrackActionsSheet.show(context, track),
      onLongPress: () => TrackActionsSheet.show(context, track),
    );
  }
}

class _SearchSkeleton extends StatelessWidget {
  const _SearchSkeleton();

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context)
        .colorScheme
        .surfaceContainerHighest
        .withValues(alpha: 0.75);
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 10),
      itemCount: 7,
      itemBuilder: (_, __) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FractionallySizedBox(
                    widthFactor: 0.78,
                    child: Container(height: 12, color: color),
                  ),
                  const SizedBox(height: 10),
                  FractionallySizedBox(
                    widthFactor: 0.48,
                    child: Container(height: 10, color: color),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchError extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  const _SearchError({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off_rounded, size: 42),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}

class _BrowseCategory {
  final String name;
  final Color color;
  final String query;
  const _BrowseCategory(this.name, this.color, this.query);
}

class _BrowseCard extends StatelessWidget {
  final _BrowseCategory category;
  final VoidCallback onTap;
  const _BrowseCard({required this.category, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              category.color,
              Color.lerp(category.color, Colors.black, 0.42)!,
            ],
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Text(
              category.name,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w800,
              ),
            ),
            Positioned(
              right: -8,
              bottom: -10,
              child: Transform.rotate(
                angle: 0.4,
                child: Icon(
                  Icons.music_note_rounded,
                  size: 46,
                  color: Colors.black.withValues(alpha: 0.22),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Artist results render as a grid of round-thumbnail cards. If the
/// server returned real channel results (id prefix "ytch:") we render
/// those directly; otherwise we fall back to deduplicating the track
/// results by author name so the tab is never empty.
class _ArtistsGrid extends StatelessWidget {
  final List<Track> artists;
  const _ArtistsGrid({required this.artists});

  @override
  Widget build(BuildContext context) {
    final channels = artists.where((t) => t.id.startsWith('ytch:')).toList();
    final uniqueArtists = <Track>[];
    if (channels.isNotEmpty) {
      uniqueArtists.addAll(channels);
    } else {
      // Fall back to deduping the mixed-track results by author.
      final seen = <String>{};
      for (final t in artists) {
        if (seen.add(t.artist.toLowerCase())) uniqueArtists.add(t);
      }
    }

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 16,
        crossAxisSpacing: 12,
        childAspectRatio: 0.78,
      ),
      itemCount: uniqueArtists.length,
      itemBuilder: (context, i) {
        final t = uniqueArtists[i];
        // For channel entries the display name is the channel title;
        // for fallback dedup entries it's the track artist field.
        final isChannel = t.id.startsWith('ytch:');
        final displayName = isChannel ? t.title : t.artist;
        return Pressable(
          onTap: () => Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => ArtistScreen(
              artistName: displayName,
              seedThumbnail: t.thumbnailUrl,
              channelId: isChannel ? t.sourceVideoId : null,
            ),
          )),
          child: Column(
            children: [
              ClipOval(
                child: TrackArtwork(
                  url: t.thumbnailUrl,
                  width: 90,
                  height: 90,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                displayName,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Row tile for a channel result inside the "All" search tab.
class _ChannelTile extends StatelessWidget {
  final Track channel;
  final VoidCallback onTap;
  const _ChannelTile({required this.channel, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      onTap: onTap,
      leading: ClipOval(
        child: TrackArtwork(
          url: channel.thumbnailUrl,
          width: 44,
          height: 44,
        ),
      ),
      title: Text(
        channel.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w700),
      ),
      subtitle: Text(
        'Channel · ${channel.artist}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
        ),
      ),
      trailing: const Icon(Icons.arrow_forward_ios, size: 14),
    );
  }
}
