import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:melody/core/async_cache.dart';

void main() {
  group('AsyncCache', () {
    test('dedups concurrent gets for the same key', () async {
      final cache = AsyncCache<String, int>(ttl: const Duration(minutes: 5));
      var computeCount = 0;
      final completer = Completer<int>();

      Future<int> compute() {
        computeCount++;
        return completer.future;
      }

      // Two concurrent requests for the same key while the first is still
      // in flight — compute must run only once.
      final a = cache.get('k', compute);
      final b = cache.get('k', compute);
      expect(computeCount, 1);

      completer.complete(42);
      expect(await a, 42);
      expect(await b, 42);
      expect(computeCount, 1);
    });

    test('caches a completed value until TTL expires', () async {
      var now = DateTime(2026, 1, 1, 12, 0, 0);
      final cache = AsyncCache<String, int>(
        ttl: const Duration(minutes: 5),
        clock: () => now,
      );
      var computeCount = 0;
      Future<int> compute() async => ++computeCount;

      expect(await cache.get('k', compute), 1);
      // Within TTL: served from cache.
      now = now.add(const Duration(minutes: 4));
      expect(await cache.get('k', compute), 1);
      expect(computeCount, 1);

      // Past TTL: recomputed.
      now = now.add(const Duration(minutes: 2));
      expect(await cache.get('k', compute), 2);
      expect(computeCount, 2);
    });

    test('does not cache a failed computation', () async {
      final cache = AsyncCache<String, int>(ttl: const Duration(minutes: 5));
      var attempt = 0;
      Future<int> compute() async {
        attempt++;
        if (attempt == 1) throw StateError('fail');
        return 7;
      }

      await expectLater(cache.get('k', compute), throwsStateError);
      // The failure was cleared, so the retry recomputes and succeeds.
      expect(await cache.get('k', compute), 7);
      expect(attempt, 2);
    });

    test('different keys compute independently', () async {
      final cache = AsyncCache<String, String>(ttl: const Duration(minutes: 5));
      Future<String> compute(String k) async => 'v-$k';

      expect(await cache.get('a', () => compute('a')), 'v-a');
      expect(await cache.get('b', () => compute('b')), 'v-b');
    });

    test('invalidate forces recompute', () async {
      final cache = AsyncCache<String, int>(ttl: const Duration(minutes: 5));
      var computeCount = 0;
      Future<int> compute() async => ++computeCount;

      expect(await cache.get('k', compute), 1);
      cache.invalidate('k');
      expect(await cache.get('k', compute), 2);
    });
  });
}
