import 'package:flutter_test/flutter_test.dart';
import 'package:melody/data/models/track.dart';
import 'package:melody/services/audio_handler.dart';

Track _t(String id) => Track(
      id: id,
      title: 'title-$id',
      artist: 'artist-$id',
      thumbnailUrl: 'https://example.com/$id.jpg',
      duration: const Duration(minutes: 3),
      sourceVideoId: id,
      addedAt: DateTime(2026, 1, 1),
    );

List<Track> _q(List<String> ids) => ids.map(_t).toList();

List<String> _ids(List<Track> q) => q.map((t) => t.id).toList();

void main() {
  group('shuffleUpcoming', () {
    test('keeps current track and history in place', () {
      final queue = _q(['a', 'b', 'c', 'd', 'e']);
      // Currently playing index 1 ("b"). "a" and "b" must stay put.
      final result = shuffleUpcoming(queue, 1);
      expect(_ids(result).sublist(0, 2), ['a', 'b']);
    });

    test('only reorders upcoming tracks (same set, same length)', () {
      final queue = _q(['a', 'b', 'c', 'd', 'e']);
      final result = shuffleUpcoming(queue, 1);
      expect(result.length, queue.length);
      // Same multiset of ids overall — nothing dropped or duplicated.
      expect(_ids(result).toSet(), _ids(queue).toSet());
      // Upcoming portion contains exactly the original upcoming tracks.
      expect(result.sublist(2).map((t) => t.id).toSet(), {'c', 'd', 'e'});
    });

    test('current track at end leaves queue unchanged', () {
      final queue = _q(['a', 'b', 'c']);
      final result = shuffleUpcoming(queue, 2);
      expect(_ids(result), ['a', 'b', 'c']);
    });

    test('handles empty queue', () {
      expect(shuffleUpcoming(<Track>[], 0), isEmpty);
    });

    test('clamps out-of-range currentIndex', () {
      final queue = _q(['a', 'b']);
      // currentIndex beyond the end should not throw; nothing to shuffle.
      final result = shuffleUpcoming(queue, 99);
      expect(_ids(result), ['a', 'b']);
    });
  });

  group('restoreOrder', () {
    test('restores original order for surviving tracks', () {
      final saved = _q(['a', 'b', 'c', 'd']);
      // Shuffled current order of the same tracks.
      final current = _q(['c', 'a', 'd', 'b']);
      final result = restoreOrder(saved, current);
      expect(_ids(result), ['a', 'b', 'c', 'd']);
    });

    test('appends tracks added while shuffled', () {
      final saved = _q(['a', 'b', 'c']);
      // "x" and "y" were autoplayed in while shuffle was on.
      final current = _q(['b', 'x', 'a', 'y', 'c']);
      final result = restoreOrder(saved, current);
      // Original order first, then new tracks in current order.
      expect(_ids(result), ['a', 'b', 'c', 'x', 'y']);
    });

    test('drops tracks removed while shuffled', () {
      final saved = _q(['a', 'b', 'c', 'd']);
      // "b" and "d" were removed from the queue while shuffled.
      final current = _q(['c', 'a']);
      final result = restoreOrder(saved, current);
      expect(_ids(result), ['a', 'c']);
    });

    test('round-trip: shuffle then restore yields original order', () {
      final original = _q(['a', 'b', 'c', 'd', 'e']);
      final shuffled = shuffleUpcoming(original, 0);
      final restored = restoreOrder(original, shuffled);
      expect(_ids(restored), _ids(original));
    });
  });
}
