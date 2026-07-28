/// Serializes playback-initiation calls so overlapping requests can never
/// interleave their mutations of the shared audio-source window, and only
/// the most recent request is allowed to commit ("latest-tap-wins").
///
/// Each [run] call:
///   1. bumps a monotonic token and captures it,
///   2. queues its body behind any in-flight body (strict ordering),
///   3. hands the body its token so the body can bail early — via
///      [isCurrent] — whenever a newer request has since been enqueued.
///
/// Extracted from the audio handler as a plain object so it can be
/// unit-tested without a platform AudioPlayer.
class InitSerializer {
  int _request = 0;
  Future<void> _chain = Future<void>.value();

  /// The token of the most recently enqueued request.
  int get currentToken => _request;

  /// True while [token] is still the newest request. Bodies should return
  /// early once this goes false so stale work never commits.
  bool isCurrent(int token) => token == _request;

  /// Queue [body] behind any in-flight body and run it exclusively. Returns
  /// a future that completes (or errors) with [body]'s result.
  Future<void> run(Future<void> Function(int token) body) {
    final token = ++_request;
    final future = _chain.then((_) => body(token));
    // Swallow errors on the internal chain so one failed body doesn't
    // poison every subsequent one; the returned future still surfaces them.
    _chain = future.then((_) {}, onError: (_) {});
    return future;
  }
}
