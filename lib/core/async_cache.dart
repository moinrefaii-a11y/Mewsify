/// A keyed async cache with TTL expiry and in-flight de-duplication.
///
/// Two guarantees, both of which the audio pipeline relies on:
///   1. **Dedup** — concurrent [get]s for the same key share a single
///      in-flight computation instead of racing (e.g. video mode's audio
///      master + video slave both resolving the same YouTube manifest,
///      which would otherwise walk the client-fallback chain twice).
///   2. **TTL cache** — a completed value is reused until [ttl] elapses,
///      after which the next [get] recomputes it (YouTube stream URLs and
///      manifests expire, so we can't cache forever).
///
/// A failed computation is NOT cached: the in-flight entry is cleared so a
/// later retry can succeed.
class AsyncCache<K, V> {
  AsyncCache({required this.ttl, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final Duration ttl;
  final DateTime Function() _clock;

  final Map<K, _Entry<V>> _cache = {};
  final Map<K, Future<V>> _inFlight = {};
  final Map<K, int> _keyEpochs = {};
  int _clearEpoch = 0;

  /// Return the cached value for [key] if still fresh, an already in-flight
  /// computation if one is running, or start [compute] otherwise.
  Future<V> get(K key, Future<V> Function() compute) {
    final entry = _cache[key];
    if (entry != null && _clock().isBefore(entry.expiresAt)) {
      return Future.value(entry.value);
    }
    final inFlight = _inFlight[key];
    if (inFlight != null) return inFlight;

    final keyEpoch = _keyEpochs[key] ?? 0;
    final clearEpoch = _clearEpoch;
    late final Future<V> future;
    future = Future<V>.sync(compute).then((value) {
      if ((_keyEpochs[key] ?? 0) == keyEpoch && _clearEpoch == clearEpoch) {
        _cache[key] = _Entry(value, _clock().add(ttl));
      }
      return value;
    }).whenComplete(() {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    });
    _inFlight[key] = future;
    return future;
  }

  /// Supersede both cached and in-flight work for [key]. Existing callers can
  /// still receive the old result, but it cannot repopulate this cache.
  void invalidate(K key) {
    _keyEpochs[key] = (_keyEpochs[key] ?? 0) + 1;
    _cache.remove(key);
    _inFlight.remove(key);
  }

  /// Supersede every cached and in-flight computation.
  void clear() {
    _clearEpoch++;
    _cache.clear();
    _inFlight.clear();
    _keyEpochs.clear();
  }
}

class _Entry<V> {
  final V value;
  final DateTime expiresAt;
  const _Entry(this.value, this.expiresAt);
}
