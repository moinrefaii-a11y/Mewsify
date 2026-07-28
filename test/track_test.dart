import 'package:flutter_test/flutter_test.dart';
import 'package:melody/data/models/track.dart';

Track _sample({
  String id = 'yt:abc',
  String artist = 'Someone',
  String thumbnailUrl = 'https://i.ytimg.com/vi/abc/hqdefault.jpg',
}) =>
    Track(
      id: id,
      title: 'A Song',
      artist: artist,
      thumbnailUrl: thumbnailUrl,
      duration: const Duration(minutes: 3),
      sourceVideoId: 'abc',
      addedAt: DateTime(2024, 1, 1),
    );

void main() {
  group('Track.copyWith', () {
    test('overrides only the fields passed', () {
      final t = _sample();
      final copy = t.copyWith(artist: 'Channel Name');
      expect(copy.artist, 'Channel Name');
      // Everything else is preserved.
      expect(copy.id, t.id);
      expect(copy.title, t.title);
      expect(copy.thumbnailUrl, t.thumbnailUrl);
      expect(copy.duration, t.duration);
      expect(copy.sourceVideoId, t.sourceVideoId);
      expect(copy.addedAt, t.addedAt);
    });

    test('with no arguments returns an equivalent track', () {
      final t = _sample();
      final copy = t.copyWith();
      expect(copy, t); // equality is by id
      expect(copy.artist, t.artist);
      expect(copy.duration, t.duration);
    });
  });

  group('Track.toMediaItem artUri guard', () {
    test('parses a valid thumbnail URL', () {
      final item = _sample().toMediaItem();
      expect(item.artUri.toString(),
          'https://i.ytimg.com/vi/abc/hqdefault.jpg');
    });

    test('empty thumbnail yields a null artUri instead of throwing', () {
      final item = _sample(thumbnailUrl: '').toMediaItem();
      expect(item.artUri, isNull);
    });

    test('scheme-less thumbnail yields a null artUri', () {
      final item = _sample(thumbnailUrl: 'not a url').toMediaItem();
      expect(item.artUri, isNull);
    });
  });
}
