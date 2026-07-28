import 'package:flutter_test/flutter_test.dart';
import 'package:melody/services/init_serializer.dart';

void main() {
  group('InitSerializer', () {
    test('runs bodies exclusively — no interleaving', () async {
      final s = InitSerializer();
      final log = <String>[];
      var active = 0;

      Future<void> body(String name, int ms) => s.run((token) async {
            active++;
            expect(active, 1, reason: 'bodies must not overlap');
            log.add('start-$name');
            await Future<void>.delayed(Duration(milliseconds: ms));
            log.add('end-$name');
            active--;
          });

      final a = body('a', 30);
      final b = body('b', 5);
      final c = body('c', 5);
      await Future.wait([a, b, c]);

      // Each body fully completes before the next starts, in enqueue order.
      expect(log, [
        'start-a', 'end-a',
        'start-b', 'end-b',
        'start-c', 'end-c',
      ]);
    });

    test('latest-tap-wins: stale bodies see isCurrent() == false', () async {
      final s = InitSerializer();
      final committed = <String>[];

      Future<void> tap(String name) => s.run((token) async {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            // Only the most recent request should commit.
            if (!s.isCurrent(token)) return;
            committed.add(name);
          });

      // Three rapid taps; only the last enqueued should win.
      final f1 = tap('first');
      final f2 = tap('second');
      final f3 = tap('third');
      await Future.wait([f1, f2, f3]);

      expect(committed, ['third']);
    });

    test('a throwing body does not poison the chain', () async {
      final s = InitSerializer();
      final ran = <String>[];

      final bad = s.run((_) async {
        throw StateError('boom');
      });
      // The failing body surfaces its error on its own future.
      await expectLater(bad, throwsStateError);

      // A subsequent body still runs.
      await s.run((_) async {
        ran.add('after');
      });
      expect(ran, ['after']);
    });

    test('currentToken increments per request', () async {
      final s = InitSerializer();
      expect(s.currentToken, 0);
      final f1 = s.run((_) async {});
      expect(s.currentToken, 1);
      final f2 = s.run((_) async {});
      expect(s.currentToken, 2);
      await Future.wait([f1, f2]);
    });
  });
}
