import 'package:flutter/material.dart';

import '../../services/data_management_service.dart';
import '../../services/diagnostic_service.dart';
import '../../services/listening_stats_service.dart';

class DataManagementScreen extends StatefulWidget {
  const DataManagementScreen({
    super.key,
    this.dataManagementService,
    this.diagnosticService,
    this.listeningStatsService,
  });

  final DataManagementService? dataManagementService;
  final DiagnosticService? diagnosticService;
  final ListeningStatsService? listeningStatsService;

  @override
  State<DataManagementScreen> createState() => _DataManagementScreenState();
}

class _DataManagementScreenState extends State<DataManagementScreen> {
  late final DataManagementService _dataService;
  DataManagementSnapshot? _snapshot;
  ManagedDataScope? _busyScope;
  Future<void>? _refreshFuture;
  int _dataGeneration = 0;
  int _requestedRefresh = 0;
  int _completedRefresh = 0;
  bool _refreshing = false;
  bool _exporting = false;
  String? _error;

  bool get _operationActive => _busyScope != null || _exporting;

  @override
  void initState() {
    super.initState();
    _dataService = widget.dataManagementService ?? DataManagementService();
    _refresh();
  }

  Future<void> _refresh({bool afterMutation = false}) {
    if (_operationActive && !afterMutation) {
      return _refreshFuture ?? Future<void>.value();
    }

    final activeRefresh = _refreshFuture;
    if (activeRefresh != null) {
      if (afterMutation) _requestedRefresh++;
      return activeRefresh;
    }

    _requestedRefresh++;
    setState(() {
      _refreshing = true;
      _error = null;
    });
    late final Future<void> refresh;
    refresh = _drainRefreshes().whenComplete(() {
      if (!identical(_refreshFuture, refresh)) return;
      _refreshFuture = null;
      if (mounted) setState(() => _refreshing = false);
    });
    _refreshFuture = refresh;
    return refresh;
  }

  Future<void> _drainRefreshes() async {
    while (_completedRefresh < _requestedRefresh) {
      final request = _requestedRefresh;
      final generation = _dataGeneration;
      try {
        final snapshot = await _dataService.inspect();
        if (mounted && generation == _dataGeneration) {
          setState(() => _snapshot = snapshot);
        }
      } catch (error) {
        if (mounted && generation == _dataGeneration) {
          setState(() => _error = 'Could not inspect local data: $error');
        }
      }
      _completedRefresh = request;
    }
  }

  Future<void> _clearScope({
    required ManagedDataScope scope,
    required String title,
    required String message,
    required String successMessage,
    required Future<void> Function() clear,
  }) async {
    if (_operationActive) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _operationActive) return;

    setState(() {
      _busyScope = scope;
      _error = null;
      _dataGeneration++;
    });
    try {
      await clear();
      await _refresh(afterMutation: true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(successMessage)),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = 'Clear failed: $error');
    } finally {
      if (mounted) setState(() => _busyScope = null);
    }
  }

  Future<void> _exportDiagnostics() async {
    if (_operationActive) return;
    final diagnostics = widget.diagnosticService;
    if (diagnostics == null) {
      setState(() {
        _error = 'Diagnostic export is unavailable until a DiagnosticService '
            'is supplied to this screen.';
      });
      return;
    }
    setState(() {
      _exporting = true;
      _error = null;
    });
    try {
      final renderObject = context.findRenderObject();
      final origin = renderObject is RenderBox
          ? renderObject.localToGlobal(Offset.zero) & renderObject.size
          : null;
      await diagnostics.exportAndShare(sharePositionOrigin: origin);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = 'Export failed: $error');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Storage & diagnostics'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            onPressed: _refreshing || _operationActive ? null : _refresh,
            icon: _refreshing
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
          children: [
            _SummaryCard(snapshot: snapshot),
            if (_error != null) ...[
              const SizedBox(height: 12),
              _ErrorBanner(message: _error!, onRetry: _refresh),
            ],
            const _SectionHeader(
              title: 'Cached content',
              subtitle: 'Temporary data that MewSify can recreate.',
            ),
            _scopeCard(
              ManagedDataScope.imageCache,
              icon: Icons.image_outlined,
              description: 'Downloaded artwork and decoded images.',
              actionLabel: 'Clear cache',
              onPressed: () => _clearScope(
                scope: ManagedDataScope.imageCache,
                title: 'Clear artwork cache?',
                message: 'Artwork will be downloaded again when needed.',
                successMessage: 'Artwork cache cleared',
                clear: () async {
                  await _dataService.clearImageCache();
                },
              ),
            ),
            _scopeCard(
              ManagedDataScope.lyricsCache,
              icon: Icons.lyrics_outlined,
              description: 'Lyrics saved for faster repeat viewing.',
              actionLabel: 'Clear lyrics',
              onPressed: () => _clearScope(
                scope: ManagedDataScope.lyricsCache,
                title: 'Clear cached lyrics?',
                message: 'Lyrics will be fetched again when available.',
                successMessage: 'Lyrics cache cleared',
                clear: () async {
                  await _dataService.clearLyricsCache();
                },
              ),
            ),
            const _SectionHeader(
              title: 'Diagnostics',
              subtitle: 'Sanitized events stored only on this device.',
            ),
            _scopeCard(
              ManagedDataScope.diagnostics,
              icon: Icons.monitor_heart_outlined,
              description: 'Up to 400 recent app events. Export is explicit.',
              actionLabel: 'Clear events',
              extraAction: TextButton.icon(
                onPressed: _operationActive ? null : _exportDiagnostics,
                icon: _exporting
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.ios_share_rounded, size: 18),
                label: const Text('Export JSON'),
              ),
              onPressed: () => _clearScope(
                scope: ManagedDataScope.diagnostics,
                title: 'Clear diagnostics?',
                message:
                    'All locally stored diagnostic events will be removed.',
                successMessage: 'Diagnostics cleared',
                clear: () async {
                  final diagnostics = widget.diagnosticService;
                  if (diagnostics != null) {
                    await diagnostics.clear();
                  } else {
                    await _dataService.clearDiagnostics();
                  }
                },
              ),
            ),
            const _SectionHeader(
              title: 'Listening activity',
              subtitle: 'Each category is independent. Your favorites and '
                  'playlists are never included.',
            ),
            _scopeCard(
              ManagedDataScope.recentSearches,
              icon: Icons.search_rounded,
              description: 'Queries shown as recent search suggestions.',
              actionLabel: 'Clear searches',
              onPressed: () => _clearScope(
                scope: ManagedDataScope.recentSearches,
                title: 'Clear recent searches?',
                message:
                    'Search suggestions from your history will be removed.',
                successMessage: 'Recent searches cleared',
                clear: () async {
                  await _dataService.clearRecentSearches();
                },
              ),
            ),
            _scopeCard(
              ManagedDataScope.listeningHistory,
              icon: Icons.history_rounded,
              description: 'Tracks shown in Recently Played.',
              actionLabel: 'Clear history',
              onPressed: () => _clearScope(
                scope: ManagedDataScope.listeningHistory,
                title: 'Clear listening history?',
                message: 'Recently Played entries will be permanently removed.',
                successMessage: 'Listening history cleared',
                clear: () async {
                  await _dataService.clearListeningHistory();
                },
              ),
            ),
            _scopeCard(
              ManagedDataScope.listeningStats,
              icon: Icons.bar_chart_rounded,
              description: 'Local play counts and listening summaries.',
              actionLabel: 'Clear stats',
              onPressed: () => _clearScope(
                scope: ManagedDataScope.listeningStats,
                title: 'Clear listening statistics?',
                message: 'Local play counts and summaries will be reset.',
                successMessage: 'Listening statistics cleared',
                clear: () async {
                  final stats = widget.listeningStatsService;
                  if (stats != null) {
                    await stats.clear();
                  } else {
                    await _dataService.clearListeningStats();
                  }
                },
              ),
            ),
            const SizedBox(height: 12),
            const _ProtectedLibraryNote(),
          ],
        ),
      ),
    );
  }

  Widget _scopeCard(
    ManagedDataScope scope, {
    required IconData icon,
    required String description,
    required String actionLabel,
    required VoidCallback onPressed,
    Widget? extraAction,
  }) {
    final stats = _snapshot?[scope];
    final busy = _busyScope == scope;
    final available = stats?.isAvailable ?? false;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .primaryContainer
                        .withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Icon(icon, size: 22),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        stats?.label ?? _labelFor(scope),
                        style:
                            Theme.of(context).textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        description,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _statsText(stats),
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                              color: available
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context).colorScheme.outline,
                            ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (extraAction != null) extraAction,
                TextButton(
                  onPressed: available && !_operationActive ? onPressed : null,
                  child: busy
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(actionLabel),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _statsText(DataScopeStats? stats) {
    if (stats == null) return 'Loading…';
    if (!stats.isAvailable) return 'Not initialized';
    final parts = <String>[];
    if (stats.entryCount != null) {
      final qualifier = stats.scope == ManagedDataScope.imageCache
          ? 'in memory'
          : stats.entryCount == 1
              ? 'entry'
              : 'entries';
      parts.add('${stats.entryCount} $qualifier');
    }
    if (stats.approximateBytes != null) {
      parts.add('about ${_formatBytes(stats.approximateBytes!)}');
    }
    return parts.isEmpty ? 'Available' : parts.join(' • ');
  }

  String _labelFor(ManagedDataScope scope) {
    switch (scope) {
      case ManagedDataScope.imageCache:
        return 'Artwork cache';
      case ManagedDataScope.lyricsCache:
        return 'Lyrics cache';
      case ManagedDataScope.diagnostics:
        return 'Diagnostics';
      case ManagedDataScope.recentSearches:
        return 'Recent searches';
      case ManagedDataScope.listeningHistory:
        return 'Listening history';
      case ManagedDataScope.listeningStats:
        return 'Listening statistics';
    }
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kibibytes = bytes / 1024;
    if (kibibytes < 1024) return '${kibibytes.toStringAsFixed(1)} KB';
    final mebibytes = kibibytes / 1024;
    if (mebibytes < 1024) return '${mebibytes.toStringAsFixed(1)} MB';
    return '${(mebibytes / 1024).toStringAsFixed(1)} GB';
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.snapshot});

  final DataManagementSnapshot? snapshot;

  @override
  Widget build(BuildContext context) {
    final bytes = snapshot?.approximateCacheBytes;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            Theme.of(context).colorScheme.primaryContainer,
            Theme.of(context).colorScheme.tertiaryContainer,
          ],
        ),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        children: [
          Icon(
            Icons.storage_rounded,
            size: 34,
            color: Theme.of(context).colorScheme.onPrimaryContainer,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  bytes == null
                      ? 'Inspecting local data…'
                      : 'About ${_DataManagementScreenState._formatBytes(bytes)} cached',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Clear only what you choose. Library content stays protected.',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 24, 4, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
          ),
          const SizedBox(height: 2),
          Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.errorContainer,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        child: Row(
          children: [
            const Icon(Icons.error_outline_rounded),
            const SizedBox(width: 10),
            Expanded(child: Text(message)),
            TextButton(onPressed: onRetry, child: const Text('Retry')),
          ],
        ),
      ),
    );
  }
}

class _ProtectedLibraryNote extends StatelessWidget {
  const _ProtectedLibraryNote();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      child: const Padding(
        padding: EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.lock_outline_rounded, size: 20),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Favorites and playlists are protected. None of the actions '
                'on this screen can remove them.',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
