import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show TakeNonce;
import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        Kind,
        RefusalWithoutDetail,
        RefusedHole,
        RefusedKindForUser,
        RefusedWithoutDetail;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

Uint8List bytesOf(String s) => utf8.encode(s);

final decisionKind = Kind.parse('decision')!;
final takeKind = Kind.parse('take')!;
final outcomeKind = Kind.parse('outcome')!;
final servingKind = Kind.parse('serving')!;

/// Bodies for the tests: a decision is `allow <driver> <action>` or
/// `deny <why>`, an action is `read:<x>` or `write:<x>`, a take is
/// `<unit> <nonce>`, an outcome is its JSON, serving is
/// `serving <driver> <unit>`. A decision `unreadable` makes `allowed` throw.
final class TestEntries implements ReadsAndWritesTakeEntries<String, String> {
  TestEntries(this.unit, {this.driver = 'web'});

  final String unit;
  final String driver;

  @override
  EntryToWrite get serving =>
      (kind: servingKind, body: bytesOf('serving $driver $unit'));

  @override
  Set<Kind> get kinds => {decisionKind, takeKind, outcomeKind};

  @override
  String? allowed(Entry entry) {
    if (entry.kind != decisionKind) return null;
    return switch (utf8.decode(entry.body).split(' ')) {
      ['unreadable'] => throw const FormatException('unreadable decision'),
      ['allow', final p, final action] when p == driver => action,
      _ => null,
    };
  }

  @override
  bool onlyReads(String action) => action.startsWith('read:');

  @override
  EntryToWrite take(TakeNonce nonce) =>
      (kind: takeKind, body: bytesOf('$unit ${nonce.hex}'));

  @override
  ({bool byThisUnit, TakeNonce nonce})? readTake(Entry entry) {
    if (entry.kind != takeKind) return null;
    return switch (utf8.decode(entry.body).split(' ')) {
      [final who, final hex] when TakeNonce.parse(hex) != null => (
        byThisUnit: who == unit,
        nonce: TakeNonce.parse(hex)!,
      ),
      _ => null,
    };
  }

  @override
  EntryToWrite outcome(String action, Outcome<String> outcome) =>
      (kind: outcomeKind, body: bytesOf(jsonEncode(outcome.toJson((o) => o))));
}

/// Waits until [check] holds, or fails after five seconds.
Future<void> eventually(Future<bool> Function() check, String what) async {
  final until = DateTime.now().add(const Duration(seconds: 5));
  while (!await check()) {
    if (DateTime.now().isAfter(until)) fail('never: $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Lets anything due to happen happen, for a test that something doesn't.
Future<void> settle() =>
    Future<void>.delayed(const Duration(milliseconds: 300));

Future<void> noWait(Duration _) async {}

/// A short wait that lets I/O run, for a stub that refuses every send.
Future<void> shortWait(Duration _) =>
    Future<void>.delayed(const Duration(milliseconds: 5));

/// The logbook's answer while the unit's process that took the chain is
/// alive.
final takerAlive = WriteResult.refused(
  const RefusedWithoutDetail(RefusalWithoutDetail.takingDriverProcessAlive),
);

/// What one test loop did.
typedef Started = ({
  DriverUnitTakeLoop<String, String> loop,
  List<String> performed,
  List<TakeLoopProblem> problems,
});

void main() {
  final me = Process.runSync('id', ['-un']).stdout.toString().trim();
  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  final loops = <DriverUnitTakeLoop<String, String>>[];

  setUp(() async {
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('at');
    service = await LogbookService.start(
      Logbook.open(Directory('${dir.path}/j')..createSync())!,
      // A take follows a decision; an outcome follows a take, or the
      // decision itself when the airlock ends it untaken.
      SenderTable.parse(
        bytesOf(
          '$me decision take outcome serving\n'
          'reads: $me *\n'
          'extends: take decision\n'
          'extends: outcome decision take\n',
        ),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
    );
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
  });

  tearDown(() async {
    for (final t in loops) {
      await t.close();
    }
    loops.clear();
    await service.close();
    dir.deleteSync(recursive: true);
  });

  Future<ObjectId> record(Kind kind, String body, [ObjectId? previous]) async =>
      switch (await writer.write(kind, bytesOf(body), previous: previous)) {
        Written(:final entry) => entry,
        final other => throw StateError('$other'),
      };

  /// The entries after [start] on its chain, oldest first.
  Future<List<Entry>> chainAfter(ObjectId start) async {
    final chain = <Entry>[];
    var at =
        await reader.tip(start) ?? (throw StateError('$start is in no chain'));
    while (at != start) {
      final entry = (await reader.get(at) as GotEntry).entry;
      chain.insert(0, entry);
      at = entry.previous!;
    }
    return chain;
  }

  /// [start]'s chain once it is [length] entries past [start].
  Future<List<Entry>> chainOf(ObjectId start, int length) async {
    late List<Entry> chain;
    await eventually(
      () async => (chain = await chainAfter(start)).length >= length,
      '$length entries after ${start.hex}',
    );
    return chain;
  }

  Outcome<String> outcomeOf(Entry entry) => Outcome.fromJson(
    JsonValue.parse(jsonDecode(utf8.decode(entry.body))),
    (output) => output.asString(),
  );

  Started start(
    String unit, {
    WritesEntry? write,
    SubscribesToEntries? subscribe,
    Future<Outcome<String>> Function(String action)? perform,
    Future<void> Function(Duration delay)? wait,
    Duration giveUpOnHoleAfter = const Duration(days: 1),
  }) {
    final performed = <String>[];
    final problems = <TakeLoopProblem>[];
    final loop = DriverUnitTakeLoop<String, String>(
      entries: TestEntries(unit),
      subscribe: subscribe ?? reader.subscribe,
      write: write ?? writer.write,
      perform: (action) async {
        performed.add(action);
        return perform == null ? Ran('did $action') : perform(action);
      },
      wait: wait ?? noWait,
      onProblem: problems.add,
      giveUpOnHoleAfter: giveUpOnHoleAfter,
    );
    loops.add(loop);
    unawaited(loop.run());
    return (loop: loop, performed: performed, problems: problems);
  }

  group('a take', () {
    test(
      'of an allow to its driver: acted on once, outcome after it',
      () async {
        final t = start('web-1');
        final d = await record(decisionKind, 'allow web write:post');
        final chain = await chainOf(d, 2);
        expect(t.performed, ['write:post']);
        expect(chain.map((e) => e.kind), [takeKind, outcomeKind]);
        expect(utf8.decode(chain[0].body), 'web-1 ${t.loop.nonce.hex}');
        expect((outcomeOf(chain[1]) as Ran<String>).output, 'did write:post');
        await settle();
        expect(t.performed, hasLength(1));
        expect(t.problems, isEmpty);
      },
    );

    test('of an allow already in the backlog', () async {
      final d = await record(decisionKind, 'allow web write:post');
      final t = start('web-1');
      await chainOf(d, 2);
      expect(t.performed, ['write:post']);
    });

    test('is not sent for an allow something already extends', () async {
      final ended = await record(decisionKind, 'allow web write:b');
      await record(outcomeKind, 'nothing ran: expired', ended);
      final t = start('web-1');
      await settle();
      expect(t.performed, isEmpty);
      expect(await chainAfter(ended), hasLength(1));
    });

    test(
      'of two allows in one driver process: each its own take, each acted on',
      () async {
        final t = start('web-1');
        final first = await record(decisionKind, 'allow web write:a');
        final second = await record(decisionKind, 'allow web write:b');
        final a = await chainOf(first, 2);
        final b = await chainOf(second, 2);
        expect(t.performed, unorderedEquals(['write:a', 'write:b']));
        expect(a.first.id, isNot(b.first.id));
      },
    );

    test('by two units racing: one wins the tip and acts', () async {
      final a = start('web-1');
      final b = start('web-2');
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      await settle();
      expect([...a.performed, ...b.performed], ['write:post']);
      expect(await chainAfter(d), hasLength(2));
      expect(chain[1].previous, chain[0].id);
    });

    test(
      'whose answer was lost: the retry is a duplicate, acted on once',
      () async {
        var lost = 0;
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            final answer = await writer.write(kind, body, previous: previous);
            if (kind == takeKind && lost++ == 0) {
              return const Unanswered('lost');
            }
            return answer;
          },
        );
        final d = await record(decisionKind, 'allow web write:post');
        await chainOf(d, 2);
        await settle();
        expect(t.performed, ['write:post']);
      },
    );

    test('that landed but whose retry was refused is still acted on: '
        'the subscription shows it', () async {
      // The first send lands and its answer is lost; the retry is refused,
      // as a logbook checking expiry before duplicates would refuse it.
      var sends = 0;
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind != takeKind) {
            return writer.write(kind, body, previous: previous);
          }
          if (sends++ == 0) {
            await writer.write(kind, body, previous: previous);
            return const Unanswered('lost');
          }
          return WriteResult.refused(
            const RefusedWithoutDetail(RefusalWithoutDetail.expired),
          );
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(t.performed, ['write:post']);
      expect(chain.last.kind, outcomeKind);
    });

    test('refused for good: reported, not sent again, nothing done', () async {
      var sends = 0;
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind != takeKind) {
            return writer.write(kind, body, previous: previous);
          }
          sends++;
          return WriteResult.refused(
            const RefusedWithoutDetail(RefusalWithoutDetail.notInTheDriverUnit),
          );
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(() async => t.problems.isNotEmpty, 'a problem');
      await settle();
      expect(sends, 1);
      expect(t.performed, isEmpty);
      expect(await chainAfter(d), isEmpty);
      expect(
        t.problems.single,
        isA<TakeRefused>()
            .having((p) => p.decision, 'decision', d)
            .having(
              (p) => p.refusal,
              'refusal',
              const RefusedWithoutDetail(
                RefusalWithoutDetail.notInTheDriverUnit,
              ),
            ),
      );
    });

    test(
      'refused not-yet: final, though the format says it may heal',
      () async {
        var sends = 0;
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            if (kind != takeKind) {
              return writer.write(kind, body, previous: previous);
            }
            sends++;
            return WriteResult.refused(
              const RefusedWithoutDetail(RefusalWithoutDetail.notYet),
            );
          },
          wait: shortWait,
        );
        final d = await record(decisionKind, 'allow web write:post');
        await eventually(() async => t.problems.isNotEmpty, 'a problem');
        await settle();
        expect(sends, 1);
        expect(t.performed, isEmpty);
        expect(
          t.problems.single,
          isA<TakeRefused>()
              .having((p) => p.decision, 'decision', d)
              .having(
                (p) => p.refusal,
                'refusal',
                const RefusedWithoutDetail(RefusalWithoutDetail.notYet),
              ),
        );
      },
    );

    test('refused for a hole that heals: sent again and acted on', () async {
      var sends = 0;
      late ObjectId d;
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async => kind == takeKind && sends++ < 2
            ? WriteResult.refused(RefusedHole(d))
            : writer.write(kind, body, previous: previous),
        wait: shortWait,
      );
      d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(sends, 3);
      expect(t.performed, ['write:post']);
      expect(t.problems, isEmpty);
    });

    test(
      'refused for a hole that never heals: given up once the waits add up',
      () async {
        var sends = 0;
        final lost = ObjectId.of(Uint8List.fromList(utf8.encode('lost')));
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            if (kind != takeKind) {
              return writer.write(kind, body, previous: previous);
            }
            sends++;
            return WriteResult.refused(RefusedHole(lost));
          },
          // Waits of 1s then 2s reach 3s, so the third hole gives up.
          giveUpOnHoleAfter: const Duration(seconds: 3),
        );
        final d = await record(decisionKind, 'allow web write:post');
        await eventually(() async => t.problems.isNotEmpty, 'a problem');
        await settle();
        expect(sends, 3);
        expect(t.performed, isEmpty);
        expect(
          t.problems.single,
          isA<HoleNotHealed>()
              .having((p) => p.decision, 'decision', d)
              .having((p) => p.hole, 'hole', lost)
              .having((p) => p.waited, 'waited', const Duration(seconds: 3)),
        );
      },
    );

    test('a hole\'s last wait is shortened to end on the limit', () async {
      var sends = 0;
      final lost = ObjectId.of(Uint8List.fromList(utf8.encode('lost')));
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind != takeKind) {
            return writer.write(kind, body, previous: previous);
          }
          sends++;
          return WriteResult.refused(RefusedHole(lost));
        },
        // A wait of 1s, then 0.5s rather than 2s.
        giveUpOnHoleAfter: const Duration(milliseconds: 1500),
      );
      await record(decisionKind, 'allow web write:post');
      await eventually(() async => t.problems.isNotEmpty, 'a problem');
      await settle();
      expect(sends, 3);
      expect(
        t.problems.single,
        isA<HoleNotHealed>().having(
          (p) => p.waited,
          'waited',
          const Duration(milliseconds: 1500),
        ),
      );
    });

    test(
      'a hole after a long backoff still gets its whole limit of waits',
      () async {
        var sends = 0;
        final lost = ObjectId.of(Uint8List.fromList(utf8.encode('lost')));
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            if (kind != takeKind) {
              return writer.write(kind, body, previous: previous);
            }
            // Waits of 1s, 2s and 4s grow the backoff to 8s before a hole.
            if (++sends <= 3) return const Unanswered('lost');
            return WriteResult.refused(RefusedHole(lost));
          },
          giveUpOnHoleAfter: const Duration(milliseconds: 1500),
        );
        await record(decisionKind, 'allow web write:post');
        await eventually(() async => t.problems.isNotEmpty, 'a problem');
        await settle();
        expect(sends, 5);
        expect(
          t.problems.single,
          isA<HoleNotHealed>().having(
            (p) => p.waited,
            'waited',
            const Duration(milliseconds: 1500),
          ),
        );
      },
    );

    test(
      'refused while the unit\'s taking process is alive: sent again',
      () async {
        var sends = 0;
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async =>
              kind == takeKind && sends++ < 2
              ? takerAlive
              : writer.write(kind, body, previous: previous),
          wait: shortWait,
        );
        final d = await record(decisionKind, 'allow web write:post');
        final chain = await chainOf(d, 2);
        expect(sends, 3);
        expect(t.performed, ['write:post']);
        expect(chain.last.kind, outcomeKind);
        expect(t.problems, isEmpty);
      },
    );

    test(
      'refused while the taking process is alive: stops once its take lands',
      () async {
        final earlier = TakeNonce.generate();
        var sends = 0;
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            if (kind != takeKind) {
              return writer.write(kind, body, previous: previous);
            }
            sends++;
            return takerAlive;
          },
          wait: shortWait,
        );
        final d = await record(decisionKind, 'allow web write:post');
        await eventually(() async => sends >= 2, 'a take sent again');
        final take = await record(takeKind, 'web-1 ${earlier.hex}', d);
        final chain = await chainOf(take, 1);
        expect(outcomeOf(chain.single), isA<StoppedPartway<String>>());
        await settle();
        final settled = sends;
        await settle();
        expect(sends, settled);
        expect(t.performed, isEmpty);
      },
    );
  });

  group('acting', () {
    test('a throwing driver records that it stopped partway', () async {
      final t = start(
        'web-1',
        perform: (_) async => throw const FileSystemException('disk gone'),
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      final outcome = outcomeOf(chain[1]) as StoppedPartway<String>;
      expect(outcome.done, isNull);
      expect(t.problems.single, isA<ActionFailed>());
    });

    test('a throwing driver\'s outcome names the exception\'s type, '
        'never its text', () async {
      start(
        'web-1',
        perform: (_) async =>
            throw const FileSystemException('disk gone', '/secret/input'),
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(utf8.decode(chain[1].body), isNot(contains('secret')));
      expect(
        (outcomeOf(chain[1]) as StoppedPartway<String>).why,
        'the driver threw FileSystemException',
      );
    });

    test('the outcome is retried until the logbook answers', () async {
      var failures = 0;
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind == outcomeKind && failures < 3) {
            failures++;
            return const WriteFailed('busy');
          }
          return writer.write(kind, body, previous: previous);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(failures, 3);
      expect(chain.last.kind, outcomeKind);
      expect(t.performed, hasLength(1));
    });

    test('an outcome refused for good is reported, not retried', () async {
      var outcomes = 0;
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind == outcomeKind) {
            outcomes++;
            return WriteResult.refused(
              RefusedKindForUser.forUid(outcomeKind, 0)!,
            );
          }
          return writer.write(kind, body, previous: previous);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 1);
      await eventually(() async => t.problems.isNotEmpty, 'a problem');
      await settle();
      expect(outcomes, 1);
      expect(
        t.problems.single,
        isA<OutcomeRefused>().having(
          (p) => p.refusal,
          'refusal',
          isA<RefusedKindForUser>(),
        ),
      );
    });

    test(
      'an outcome refused for a hole is sent until it heals, past the limit',
      () async {
        var outcomes = 0;
        final lost = ObjectId.of(Uint8List.fromList(utf8.encode('lost')));
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async =>
              kind == outcomeKind && ++outcomes <= 4
              ? WriteResult.refused(RefusedHole(lost))
              // Waits of 1s, 2s, 4s and 8s pass the 3s limit for takes.
              : writer.write(kind, body, previous: previous),
          giveUpOnHoleAfter: const Duration(seconds: 3),
        );
        final d = await record(decisionKind, 'allow web write:post');
        await chainOf(d, 2);
        expect(outcomes, 5);
        expect(t.performed, ['write:post']);
        expect(t.problems, isEmpty);
      },
    );
  });

  group('the standing duty', () {
    final earlier = TakeNonce.generate();

    test(
      'a write an earlier driver process took: may have run, never acted on',
      () async {
        final d = await record(decisionKind, 'allow web write:post');
        final take = await record(takeKind, 'web-1 ${earlier.hex}', d);
        final t = start('web-1');
        final chain = await chainOf(take, 1);
        final outcome = outcomeOf(chain.single) as StoppedPartway<String>;
        expect(outcome.done, isNull);
        await settle();
        expect(t.performed, isEmpty);
      },
    );

    test('a read an earlier driver process took: read again', () async {
      final d = await record(decisionKind, 'allow web read:page');
      final take = await record(takeKind, 'web-1 ${earlier.hex}', d);
      final t = start('web-1');
      final chain = await chainOf(take, 1);
      expect(outcomeOf(chain.single), isA<Ran<String>>());
      expect(t.performed, ['read:page']);
    });

    test(
      'finishes an earlier driver process\'s take that lands after it started',
      () async {
        // This process can't take the allow (its takes are refused), so the
        // earlier process's take, written afterwards, is what extends it.
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async => kind == takeKind
              ? WriteResult.refused(
                  const RefusedWithoutDetail(
                    RefusalWithoutDetail.notInTheDriverUnit,
                  ),
                )
              : writer.write(kind, body, previous: previous),
        );
        final d = await record(decisionKind, 'allow web write:post');
        await settle();
        final take = await record(takeKind, 'web-1 ${earlier.hex}', d);
        final chain = await chainOf(take, 1);
        expect(outcomeOf(chain.single), isA<StoppedPartway<String>>());
        expect(t.performed, isEmpty);
      },
    );

    test(
      'its outcome, refused while the taking process is alive, is sent again',
      () async {
        final d = await record(decisionKind, 'allow web write:post');
        final take = await record(takeKind, 'web-1 ${earlier.hex}', d);
        var outcomes = 0;
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async =>
              kind == outcomeKind && outcomes++ < 2
              ? takerAlive
              : writer.write(kind, body, previous: previous),
          wait: shortWait,
        );
        final chain = await chainOf(take, 1);
        expect(outcomes, 3);
        expect(outcomeOf(chain.single), isA<StoppedPartway<String>>());
        expect(t.problems, isEmpty);
      },
    );

    test('leaves alone another unit\'s take, and a finished one', () async {
      final d1 = await record(decisionKind, 'allow web write:a');
      final other = await record(takeKind, 'web-2 ${earlier.hex}', d1);
      final d2 = await record(decisionKind, 'allow web write:b');
      final done = await record(takeKind, 'web-1 ${earlier.hex}', d2);
      await record(outcomeKind, 'its own outcome', done);
      final t = start('web-1');
      await settle();
      expect(await chainAfter(other), isEmpty);
      expect(await chainAfter(done), hasLength(1));
      expect(t.performed, isEmpty);
    });
  });

  group('what the loop holds', () {
    Future<void> holds(Started t, int chains) async {
      try {
        await eventually(
          () async => t.loop.openChains == chains,
          'holding $chains chains',
        );
      } on TestFailure {
        // The count when the wait gave up, not when it began.
        fail('never: holding $chains chains; still ${t.loop.openChains}');
      }
    }

    test('a chain is dropped once its outcome is seen', () async {
      final t = start('web-1');
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      await holds(t, 0);
    });

    test(
      'an earlier driver process\'s take is dropped once finished',
      () async {
        final d = await record(decisionKind, 'allow web write:post');
        final take = await record(
          takeKind,
          'web-1 ${TakeNonce.generate().hex}',
          d,
        );
        final t = start('web-1');
        await chainOf(take, 1);
        await holds(t, 0);
      },
    );

    test('nothing is held for what is not this unit\'s', () async {
      final taken = await record(decisionKind, 'allow web write:a');
      await record(takeKind, 'web-2 ${TakeNonce.generate().hex}', taken);
      final ended = await record(decisionKind, 'allow web write:b');
      await record(outcomeKind, 'nothing ran: expired', ended);
      await record(decisionKind, 'allow files write:c');
      await record(decisionKind, 'deny no');
      // Acted on only after the backlog above has been read.
      final last = await record(decisionKind, 'allow web write:d');
      final t = start('web-1');
      await chainOf(last, 2);
      await holds(t, 0);
      expect(t.performed, ['write:d']);
    });

    test('an allow not yet taken is held until the airlock ends it', () async {
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async => kind == takeKind
            ? WriteResult.refused(
                const RefusedWithoutDetail(
                  RefusalWithoutDetail.notInTheDriverUnit,
                ),
              )
            : writer.write(kind, body, previous: previous),
      );
      final d = await record(decisionKind, 'allow web write:post');
      await holds(t, 1);
      await record(outcomeKind, 'nothing ran: expired', d);
      await holds(t, 0);
    });

    test(
      'a take answered after its outcome is seen is not acted on again',
      () async {
        late ObjectId d;
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            final answer = await writer.write(kind, body, previous: previous);
            if (kind == takeKind) {
              // The subscription acts on the take and its outcome lands, and
              // the chain is dropped, before this answer arrives.
              await chainOf(d, 2);
              await eventually(
                () async => loops.last.openChains == 0,
                'the chain dropped',
              );
            }
            return answer;
          },
        );
        d = await record(decisionKind, 'allow web write:post');
        await chainOf(d, 2);
        await settle();
        expect(t.performed, ['write:post']);
        expect(await chainAfter(d), hasLength(2));
      },
    );
  });

  group('serving', () {
    /// Every serving entry in the logbook, as their bodies.
    Future<List<String>> servingEntries() async {
      final seen = <String>[];
      await for (final item in reader.subscribe(kinds: {servingKind})) {
        if (item is CaughtUp) break;
        if (item case Entry(:final body, :final previous)) {
          expect(previous, isNull, reason: 'serving is a root entry');
          seen.add(utf8.decode(body));
        }
      }
      return seen;
    }

    test('is written as a root before the loop subscribes', () async {
      var servingLanded = false;
      var servingBeforeSubscribe = false;
      start(
        'web-1',
        write: (kind, body, {previous}) async {
          final result = await writer.write(kind, body, previous: previous);
          if (kind == servingKind) servingLanded = true;
          return result;
        },
        subscribe: ({kinds, from}) {
          servingBeforeSubscribe = servingLanded;
          return reader.subscribe(kinds: kinds, from: from);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(servingBeforeSubscribe, isTrue);
      expect(await servingEntries(), ['serving web web-1']);
    });

    test('is written once, not again when the subscription reopens', () async {
      var servings = 0;
      var subscriptions = 0;
      start(
        'web-1',
        write: (kind, body, {previous}) {
          if (kind == servingKind) servings++;
          return writer.write(kind, body, previous: previous);
        },
        subscribe: ({kinds, from}) {
          subscriptions++;
          if (subscriptions == 1) {
            return Stream<Subscribed>.error(const ReadUnreachable('gone'));
          }
          return reader.subscribe(kinds: kinds, from: from);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(subscriptions, 2);
      expect(servings, 1);
    });

    test('already recorded by this run: the loop goes on', () async {
      await record(servingKind, 'serving web web-1');
      final t = start('web-1');
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(t.performed, ['write:post']);
      expect(await servingEntries(), ['serving web web-1']);
    });

    test(
      'unanswered: sent again, and nothing is taken until it lands',
      () async {
        var failures = 0;
        final landed = Completer<void>();
        final t = start(
          'web-1',
          write: (kind, body, {previous}) async {
            if (kind == servingKind) {
              if (failures < 3) {
                failures++;
                return const Unanswered('no reply');
              }
              await landed.future;
            }
            return writer.write(kind, body, previous: previous);
          },
        );
        final d = await record(decisionKind, 'allow web write:post');
        await eventually(() async => failures == 3, 'three failed sends');
        await settle();
        expect(t.performed, isEmpty);
        expect(await chainAfter(d), isEmpty);
        landed.complete();
        await chainOf(d, 2);
        expect(t.performed, ['write:post']);
        expect(t.problems, everyElement(isA<ServingUnanswered>()));
        expect(t.problems, hasLength(3));
      },
    );

    test('refused: run throws, and the loop never subscribes', () async {
      var subscribed = false;
      final loop = DriverUnitTakeLoop<String, String>(
        entries: TestEntries('web-1'),
        subscribe: ({kinds, from}) {
          subscribed = true;
          return reader.subscribe(kinds: kinds, from: from);
        },
        write: (kind, body, {previous}) async =>
            WriteResult.refused(RefusedKindForUser.forUid(servingKind, 0)!),
        perform: (_) async => Ran('never'),
        wait: noWait,
        onProblem: (_) {},
      );
      await expectLater(
        loop.run(),
        throwsA(
          isA<ServingRefused>().having(
            (e) => e.refusal,
            'refusal',
            isA<RefusedKindForUser>(),
          ),
        ),
      );
      expect(subscribed, isFalse);
    });
  });

  group('the subscription', () {
    test('broken, is taken up again from the last entry seen', () async {
      final seen = await record(decisionKind, 'allow files write:a');
      final seenEntry = (await reader.get(seen) as GotEntry).entry;
      var subscriptions = 0;
      ObjectId? resumedFrom;
      final t = start(
        'web-1',
        subscribe: ({kinds, from}) {
          subscriptions++;
          if (subscriptions == 1) {
            // Delivers one entry, then breaks.
            final first = StreamController<Subscribed>()
              ..add(seenEntry)
              ..addError(const ReadUnreachable('gone'));
            unawaited(first.close());
            return first.stream;
          }
          resumedFrom = from;
          return reader.subscribe(kinds: kinds, from: from);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(subscriptions, 2);
      expect(resumedFrom, seen);
      expect(t.problems.single, isA<ReadInterrupted>());
    });

    test('refused, ends the loop', () async {
      final loop = DriverUnitTakeLoop<String, String>(
        entries: TestEntries('web-1'),
        subscribe: ({kinds, from}) =>
            Stream<Subscribed>.error(const ReadRefused('not-granted take')),
        write: writer.write,
        perform: (_) async => Ran('never'),
        wait: noWait,
        onProblem: (_) {},
      );
      await expectLater(loop.run(), throwsA(isA<ReadRefused>()));
    });

    test('reopened, reads its backlog before taking anything', () async {
      var takes = 0;
      var subscriptions = 0;
      final reopen = Completer<void>();
      start(
        'web-1',
        write: (kind, body, {previous}) {
          if (kind == takeKind) takes++;
          return writer.write(kind, body, previous: previous);
        },
        subscribe: ({kinds, from}) {
          subscriptions++;
          if (subscriptions > 1) {
            return reader.subscribe(kinds: kinds, from: from);
          }
          // Caught up on an empty logbook, then broken.
          final first = StreamController<Subscribed>()
            ..add(const CaughtUp(null))
            ..addError(const ReadUnreachable('gone'));
          unawaited(first.close());
          return first.stream;
        },
        wait: (_) => reopen.future,
      );
      await eventually(
        () async => subscriptions == 1,
        'the first subscription',
      );
      final d = await record(decisionKind, 'allow web write:post');
      await record(takeKind, 'web-2 ${TakeNonce.generate().hex}', d);
      reopen.complete();
      await eventually(() async => subscriptions == 2, 'a second subscription');
      await settle();
      expect(takes, 0);
    });

    test(
      'an entry the implementation can\'t read is reported and skipped',
      () async {
        final bad = await record(decisionKind, 'unreadable');
        final t = start('web-1');
        final d = await record(decisionKind, 'allow web write:post');
        await chainOf(d, 2);
        expect(t.performed, ['write:post']);
        expect(
          t.problems.single,
          isA<EntryUnreadable>().having((p) => p.entry, 'entry', bad),
        );
      },
    );
  });

  group('closing', () {
    test(
      'does not throw when the serving write it waits for is refused',
      () async {
        var servingSent = false;
        final answer = Completer<void>();
        final loop = DriverUnitTakeLoop<String, String>(
          entries: TestEntries('web-1'),
          subscribe: reader.subscribe,
          write: (kind, body, {previous}) async {
            servingSent = true;
            await answer.future;
            return WriteResult.refused(
              RefusedKindForUser.forUid(servingKind, 0)!,
            );
          },
          perform: (_) async => Ran('never'),
          wait: noWait,
          onProblem: (_) {},
        );
        final running = expectLater(loop.run(), throwsA(isA<ServingRefused>()));
        await eventually(() async => servingSent, 'the serving entry sent');
        final closing = loop.close();
        answer.complete();
        await expectLater(closing, completes);
        await running;
      },
    );

    test('waits for a serving write still unanswered', () async {
      var servingSent = false;
      final answer = Completer<void>();
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind == servingKind) {
            servingSent = true;
            await answer.future;
          }
          return writer.write(kind, body, previous: previous);
        },
      );
      await eventually(() async => servingSent, 'the serving entry sent');
      var closed = false;
      final closing = t.loop.close().then((_) => closed = true);
      await settle();
      expect(closed, isFalse);
      answer.complete();
      await closing;
    });

    test('waits for an action in flight and its outcome', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final t = start(
        'web-1',
        perform: (action) async {
          started.complete();
          await release.future;
          return Ran('did $action');
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await started.future;
      var closed = false;
      final closing = t.loop.close().then((_) => closed = true);
      await settle();
      expect(closed, isFalse);
      release.complete();
      await closing;
      expect((await chainAfter(d)).map((e) => e.kind), [takeKind, outcomeKind]);
    });

    test('a take answered after close is not acted on', () async {
      var takeSent = false;
      final answer = Completer<void>();
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind == takeKind) {
            takeSent = true;
            await answer.future;
          }
          return writer.write(kind, body, previous: previous);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(() async => takeSent, 'a take sent');
      final closing = t.loop.close();
      answer.complete();
      await closing;
      await settle();
      expect(t.performed, isEmpty);
      expect((await chainAfter(d)).map((e) => e.kind), [takeKind]);
    });

    test('stops an outcome retry, even one waiting to retry', () async {
      var outcomes = 0;
      final waiting = Completer<void>();
      final t = start(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind == outcomeKind) {
            outcomes++;
            return const WriteFailed('busy');
          }
          return writer.write(kind, body, previous: previous);
        },
        // A wait that never ends by itself: only close ends it.
        wait: (_) {
          if (!waiting.isCompleted) waiting.complete();
          return Completer<void>().future;
        },
      );
      await record(decisionKind, 'allow web write:post');
      await waiting.future;
      await t.loop.close();
      await settle();
      expect(outcomes, 1);
    });
  });
}
