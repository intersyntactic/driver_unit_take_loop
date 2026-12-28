import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart'
    show JsonFieldException, JsonValue;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_service/is_logbook_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        Kind,
        RefusalWithoutDetail,
        RefusedHole,
        RefusedKindForUser,
        RefusedMissionEnded,
        RefusedTrajectoryClosed,
        RefusedWithoutDetail,
        SenderWritableKind,
        WriteRefusal,
        TakeNonce,
        UserId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

Uint8List bytesOf(String s) => utf8.encode(s);

final decisionKind = Kind.parse('decision')!;
// A plain kind standing in for a take: the logbook's own `take` kind checks
// the taker's driver process, which these tests don't run.
final takeKind = Kind.parse('claim')!;
final outcomeKind = Kind.parse('outcome')!;
final servingKind = Kind.parse('serving')!;

/// Bodies for the tests: a decision is `allow <driver> <action>` or
/// `deny <why>`, an action is `read:<x>` or `write:<x>`, a take is
/// `<unit> <nonce>`, an outcome is its JSON, serving is
/// `serving <driver> <unit>`. A decision `unreadable` makes `allowed` throw,
/// and `outcome` throws for every outcome unless [encodesOutcomes].
final class TestEntries implements ReadsAndWritesTakeEntries<String, String> {
  TestEntries(
    this.unit, {
    this.driver = 'web',
    this.encodesOutcomes = true,
    this.readsTakes = true,
  });

  final String unit;
  final String driver;
  final bool encodesOutcomes;

  /// False: reading any take throws.
  final bool readsTakes;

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
    if (!readsTakes) throw const FormatException('unreadable take');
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
      encodesOutcomes
      ? (kind: outcomeKind, body: bytesOf(jsonEncode(outcome.toJson((o) => o))))
      : throw const FormatException('no outcome encodes');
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

/// What a test's prepare makes: numbered in the order prepared.
final class Prepared {
  Prepared(this.n);

  final int n;
}

/// A preparer that logs to [events] and answers with [answer], given the
/// action and how many times it has been asked before; by default
/// [Ready] with the next [Prepared].
final class TestPreparer implements PreparesTakes<String, Prepared> {
  TestPreparer(this.events, {this.answer, this.whileReleasing});

  final List<String> events;
  final FutureOr<Preparation<Prepared>?> Function(String action, int asked)?
  answer;
  final Future<void> Function()? whileReleasing;
  var _asked = 0;
  var _made = 0;

  @override
  Future<Preparation<Prepared>> prepare(String action) async {
    events.add('prepare $action');
    final asked = _asked++;
    return await answer?.call(action, asked) ?? Ready(Prepared(++_made));
  }

  @override
  Future<void> release(Prepared prepared) async {
    events.add('release ${prepared.n}');
    await whileReleasing?.call();
  }
}

/// Throws from its first [prepare] before returning a future, as one that
/// isn't `async` does, then prepares.
final class ThrowsAtOnceThenPrepares
    implements PreparesTakes<String, Prepared> {
  ThrowsAtOnceThenPrepares(this.events);

  final List<String> events;

  @override
  Future<Preparation<Prepared>> prepare(String action) {
    if (events.isEmpty) {
      events.add('threw');
      throw const FileSystemException('gone');
    }
    events.add('prepared');
    return Future.value(Ready(Prepared(1)));
  }

  @override
  Future<void> release(Prepared prepared) async => events.add('released');
}

/// What one test loop did.
typedef Started = ({
  DriverUnitTakeLoop<String, String> loop,
  List<String> performed,
  List<TakeLoopProblem> problems,
  List<ObjectId?> caughtUp,
});

void main() {
  final me = Process.runSync('id', ['-un']).stdout.toString().trim();
  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  final loops = <DriverUnitTakeLoop<String, String>>[];
  final preparingLoops =
      <PreparingDriverUnitTakeLoop<String, String, Prepared>>[];

  setUp(() async {
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('at');
    service = await LogbookService.start(
      LogbookService.openRecord(Directory('${dir.path}/j')..createSync())!,
      // A take follows a decision; an outcome follows a take, or the
      // decision itself when the flight director ends it untaken.
      SenderTable.parse(
        bytesOf(
          '$me decision claim outcome serving\n'
          'reads: $me *\n'
          'extends: claim decision\n'
          'extends: outcome decision claim\n',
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
    for (final t in preparingLoops) {
      await t.close();
    }
    preparingLoops.clear();
    await service.close();
    dir.deleteSync(recursive: true);
  });

  Future<ObjectId> record(
    SenderWritableKind kind,
    String body, [
    ObjectId? previous,
  ]) async =>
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
    bool encodesOutcomes = true,
  }) {
    final performed = <String>[];
    final problems = <TakeLoopProblem>[];
    final caughtUp = <ObjectId?>[];
    final loop = DriverUnitTakeLoop<String, String>(
      entries: TestEntries(unit, encodesOutcomes: encodesOutcomes),
      subscribe: subscribe ?? reader.subscribe,
      write: write ?? writer.write,
      perform: (action) async {
        performed.add(action);
        return perform == null ? Ran('did $action') : perform(action);
      },
      wait: wait ?? noWait,
      onProblem: problems.add,
      onCaughtUp: caughtUp.add,
      giveUpOnHoleAfter: giveUpOnHoleAfter,
    );
    loops.add(loop);
    unawaited(loop.run());
    return (
      loop: loop,
      performed: performed,
      problems: problems,
      caughtUp: caughtUp,
    );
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

    test(
      'an outcome JSON can\'t carry records that it stopped partway',
      () async {
        final t = start('web-1', perform: (_) async => Ran('out\uFDD0'));
        final d = await record(decisionKind, 'allow web write:post');
        final chain = await chainOf(d, 2);
        final outcome = outcomeOf(chain[1]) as StoppedPartway<String>;
        expect(outcome.why, unencodableAfterRunning.why);
        expect(outcome.done, isNull);
        final problem = t.problems.single as OutcomeUnencodable;
        expect(problem.take, chain[0].id);
        expect(problem.exception, isA<JsonFieldException>());
      },
    );

    test('a nothing-ran JSON can\'t carry records that nothing ran', () async {
      final t = start(
        'web-1',
        perform: (_) async => const NothingRan('refused: \uFDD0'),
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      final outcome = outcomeOf(chain[1]) as NothingRan;
      expect(outcome.why, unencodableNothingRan.why);
      expect(t.problems.single, isA<OutcomeUnencodable>());
    });

    test('an outcome nothing can encode is reported twice, and the loop goes '
        'on', () async {
      final t = start('web-1', encodesOutcomes: false);
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(
        () async => t.problems.length >= 2,
        'both encodings reported',
      );
      expect(t.problems.take(2), [
        isA<OutcomeUnencodable>(),
        isA<OutcomeLost>(),
      ]);
      final take = (await chainAfter(d)).single;
      expect(
        '${t.problems[1]}',
        startsWith('no outcome of take ${take.id.hex} could be written: '),
      );
      final d2 = await record(decisionKind, 'allow web read:feed');
      await eventually(
        () async => t.performed.contains('read:feed'),
        'the next allow acted on',
      );
      expect(await chainAfter(d2), hasLength(1));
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
              RefusedKindForUser(outcomeKind, UserId.parse(0)!),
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

    test(
      'an allow not yet taken is held until the flight director ends it',
      () async {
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
      },
    );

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
        write: (kind, body, {previous}) async => WriteResult.refused(
          RefusedKindForUser(servingKind, UserId.parse(0)!),
        ),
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

    test('ended with no failure, is reported and taken up again', () async {
      final seen = await record(decisionKind, 'allow files write:a');
      final seenEntry = (await reader.get(seen) as GotEntry).entry;
      var subscriptions = 0;
      final t = start(
        'web-1',
        subscribe: ({kinds, from}) {
          subscriptions++;
          if (subscriptions == 1) {
            // Delivers one entry, then ends as a restarted logbook's does.
            final first = StreamController<Subscribed>()..add(seenEntry);
            unawaited(first.close());
            return first.stream;
          }
          return reader.subscribe(kinds: kinds, from: from);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(subscriptions, 2);
      expect(
        t.problems.single,
        isA<SubscriptionEnded>().having((p) => p.after, 'after', seen),
      );
      expect(
        '${t.problems.single}',
        'subscription ended; subscribing again after ${seen.hex}',
      );
      // The first subscription ended before its backlog was read; only the
      // second caught up.
      expect(t.caughtUp, hasLength(1));
    });

    test('caught up, is told so each time, the first included', () async {
      final seen = await record(decisionKind, 'allow files write:a');
      var subscriptions = 0;
      final reopen = Completer<void>();
      final t = start(
        'web-1',
        subscribe: ({kinds, from}) {
          subscriptions++;
          if (subscriptions == 1) {
            // Reads the backlog, then ends when the test says.
            final first = StreamController<Subscribed>();
            final inner = reader
                .subscribe(kinds: kinds, from: from)
                .listen(first.add);
            unawaited(
              reopen.future.then((_) async {
                await inner.cancel();
                await first.close();
              }),
            );
            return first.stream;
          }
          return reader.subscribe(kinds: kinds, from: from);
        },
      );
      await settle();
      expect(t.caughtUp, [seen]);
      reopen.complete();
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      expect(subscriptions, 2);
      expect(t.caughtUp, hasLength(2));
      expect(t.caughtUp.first, seen);
    });

    test('ended by close, is not reported', () async {
      final problems = <TakeLoopProblem>[];
      final subscribed = Completer<void>();
      final loop = DriverUnitTakeLoop<String, String>(
        entries: TestEntries('web-1'),
        subscribe: ({kinds, from}) {
          if (!subscribed.isCompleted) subscribed.complete();
          return reader.subscribe(kinds: kinds, from: from);
        },
        write: writer.write,
        perform: (_) async => Ran('never'),
        wait: noWait,
        onProblem: problems.add,
      );
      final running = loop.run();
      await subscribed.future;
      await loop.close();
      await running;
      expect(problems, isEmpty);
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

  group('preparing', () {
    ({
      PreparingDriverUnitTakeLoop<String, String, Prepared> loop,
      List<String> events,
      List<TakeLoopProblem> problems,
    })
    startPreparing(
      String unit, {
      FutureOr<Preparation<Prepared>?> Function(String action, int asked)?
      answer,
      WritesEntry? write,
      SubscribesToEntries? subscribe,
      Future<void> Function(Duration delay)? wait,
      Future<void> Function()? whilePerforming,
      Future<void> Function()? whileReleasing,
      bool readsTakes = true,
    }) {
      final events = <String>[];
      final problems = <TakeLoopProblem>[];
      final send = write ?? writer.write;
      final loop = PreparingDriverUnitTakeLoop<String, String, Prepared>(
        entries: TestEntries(unit, readsTakes: readsTakes),
        subscribe: subscribe ?? reader.subscribe,
        write: (kind, body, {previous}) {
          if (kind != servingKind) events.add('write $kind');
          return send(kind, body, previous: previous);
        },
        preparer: TestPreparer(
          events,
          answer: answer,
          whileReleasing: whileReleasing,
        ),
        perform: (action, taken) async {
          events.add(switch (taken) {
            ThisProcessTook(:final prepared) =>
              'perform $action this ${prepared.n}',
            EarlierProcessTook() => 'perform $action earlier',
          });
          await (whilePerforming?.call() ??
              Future<void>.delayed(Duration.zero));
          events.add('performed $action');
          return Ran('did $action');
        },
        wait: wait ?? noWait,
        onProblem: problems.add,
      );
      preparingLoops.add(loop);
      unawaited(loop.run());
      return (loop: loop, events: events, problems: problems);
    }

    /// Refuses every take for good, and writes everything else.
    Future<WriteResult> refuseTakes(
      SenderWritableKind kind,
      List<int> body, {
      ObjectId? previous,
    }) async => kind == takeKind
        ? WriteResult.refused(RefusedKindForUser(takeKind, UserId.parse(0)!))
        : writer.write(kind, body, previous: previous);

    test('prepares once before the first send, performs with it, and releases '
        'it before the outcome is written', () async {
      final t = startPreparing('web-1');
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(chain.map((e) => e.kind), [takeKind, outcomeKind]);
      await settle();
      expect(t.events, [
        'prepare write:post',
        'write claim',
        'perform write:post this 1',
        'performed write:post',
        'release 1',
        'write outcome',
      ]);
      expect(t.problems, isEmpty);
    });

    test('holds what it prepared across every retry of the take', () async {
      var sends = 0;
      final t = startPreparing(
        'web-1',
        write: (kind, body, {previous}) async {
          if (kind == takeKind && ++sends <= 2) {
            return const Unanswered('no answer');
          }
          return writer.write(kind, body, previous: previous);
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      await settle();
      expect(t.events.where((e) => e.startsWith('prepare')), hasLength(1));
      expect(t.events.where((e) => e == 'write claim'), hasLength(3));
      expect(t.events, contains('perform write:post this 1'));
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
    });

    test('acts on its own take seen in the subscription, its answer lost, with '
        'what it prepared', () async {
      final t = startPreparing(
        'web-1',
        // Every take lands, and its answer is lost.
        write: (kind, body, {previous}) async {
          final result = await writer.write(kind, body, previous: previous);
          return kind == takeKind ? const Unanswered('answer lost') : result;
        },
        wait: shortWait,
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(chain.map((e) => e.kind), [takeKind, outcomeKind]);
      await settle();
      expect(t.events.where((e) => e.startsWith('prepare')), hasLength(1));
      expect(t.events.where((e) => e.startsWith('perform')), [
        'perform write:post this 1',
        'performed write:post',
      ]);
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
      expect(
        t.events.indexOf('release 1'),
        greaterThan(t.events.indexOf('performed write:post')),
      );
    });

    for (final (name, refusal) in <(String, WriteRefusal)>[
      ('trajectory closed', RefusedTrajectoryClosed(ObjectId.of(bytesOf('t')))),
      ('mission ended', RefusedMissionEnded(ObjectId.of(bytesOf('m')))),
      ('expired', const RefusedWithoutDetail(RefusalWithoutDetail.expired)),
    ]) {
      test('a take refused because the $name: released at once', () async {
        final t = startPreparing(
          'web-1',
          write: (kind, body, {previous}) async => kind == takeKind
              ? WriteResult.refused(refusal)
              : writer.write(kind, body, previous: previous),
        );
        await record(decisionKind, 'allow web write:post');
        await eventually(
          () async => t.events.contains('release 1'),
          'released',
        );
        expect(t.problems.single, isA<TakeRefused>());
        expect(t.events, ['prepare write:post', 'write claim', 'release 1']);
      });
    }

    test('another process of this unit taking the allow, its outcome never '
        'written: released all the same', () async {
      final t = startPreparing(
        'web-1',
        write: (kind, body, {previous}) async =>
            kind == takeKind || kind == outcomeKind
            ? WriteResult.refused(RefusedKindForUser(kind, UserId.parse(0)!))
            : writer.write(kind, body, previous: previous),
      );
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(
        () async => t.problems.any((p) => p is TakeRefused),
        'take refused',
      );
      await record(takeKind, 'web-1 ${TakeNonce.generate().hex}', d);
      await eventually(() async => t.events.contains('release 1'), 'released');
      expect(t.events.where((e) => e.startsWith('perform')), isEmpty);
    });

    test('its own take read in a backlog, its answer lost: performed with what '
        'it prepared', () async {
      var subscriptions = 0;
      StreamController<Subscribed>? first;
      final t = startPreparing(
        'web-1',
        // The first subscription shows only decisions; the second reads
        // the take as backlog, before it has caught up.
        subscribe: ({kinds, from}) {
          if (++subscriptions > 1) {
            return reader.subscribe(kinds: kinds, from: from);
          }
          final controller = first = StreamController<Subscribed>();
          final inner = reader.subscribe(kinds: kinds, from: from).listen((
            item,
          ) {
            if (item is Entry && item.kind != decisionKind) return;
            controller.add(item);
          });
          controller.onCancel = inner.cancel;
          return controller.stream;
        },
        write: (kind, body, {previous}) async {
          final result = await writer.write(kind, body, previous: previous);
          if (kind != takeKind) return result;
          unawaited(first!.close());
          return const Unanswered('answer lost');
        },
        wait: shortWait,
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      await settle();
      expect(t.events.where((e) => e.startsWith('perform')), [
        'perform write:post this 1',
        'performed write:post',
      ]);
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
    });

    test('another process of this unit taking the allow: released', () async {
      final t = startPreparing('web-1', write: refuseTakes);
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(
        () async => t.problems.any((p) => p is TakeRefused),
        'take refused',
      );
      await record(takeKind, 'web-1 ${TakeNonce.generate().hex}', d);
      await eventually(() async => t.events.contains('release 1'), 'released');
      await settle();
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
      expect(t.events.where((e) => e.startsWith('perform')), isEmpty);
    });

    test('its take finished by another process while performing: released only '
        'once the action ends', () async {
      final performing = Completer<void>();
      final done = Completer<void>();
      // Lets the action end even when a check fails, so close doesn't wait
      // on it forever.
      addTearDown(() {
        if (!done.isCompleted) done.complete();
      });
      final t = startPreparing(
        'web-1',
        whilePerforming: () {
          performing.complete();
          return done.future;
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await performing.future;
      final take = (await chainOf(d, 1)).first.id;
      await record(outcomeKind, 'finished elsewhere', take);
      await settle();
      expect(t.events.where((e) => e.startsWith('release')), isEmpty);
      done.complete();
      await eventually(() async => t.events.contains('release 1'), 'released');
      expect(
        t.events.indexOf('release 1'),
        greaterThan(t.events.indexOf('performed write:post')),
      );
    });

    test('not yet: leaves the allow untaken, then prepares again', () async {
      final gate = Completer<void>();
      final t = startPreparing(
        'web-1',
        answer: (action, asked) =>
            asked == 0 ? const NotYet('folder not made yet') : null,
        wait: (_) => gate.future,
      );
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(() async => t.problems.isNotEmpty, 'not yet reported');
      expect(
        t.problems.single,
        isA<NotYetPrepared>().having(
          (p) => p.why,
          'why',
          'folder not made yet',
        ),
      );
      expect(await chainAfter(d), isEmpty);
      expect(t.events, ['prepare write:post']);
      gate.complete();
      await chainOf(d, 2);
      expect(t.events.where((e) => e.startsWith('prepare')), hasLength(2));
      expect(t.events, contains('perform write:post this 1'));
    });

    test('refused: takes, writes NothingRan(why), never performs', () async {
      final t = startPreparing(
        'web-1',
        answer: (action, asked) => const Refuse('no fetched folder'),
      );
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(chain.map((e) => e.kind), [takeKind, outcomeKind]);
      expect(
        outcomeOf(chain[1]),
        isA<NothingRan>().having((o) => o.why, 'why', 'no fetched folder'),
      );
      await settle();
      expect(t.events, ['prepare write:post', 'write claim', 'write outcome']);
    });

    test('a take refused for good keeps what it prepared until something else '
        'extends the allow', () async {
      final t = startPreparing('web-1', write: refuseTakes);
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(
        () async => t.problems.any((p) => p is TakeRefused),
        'take refused',
      );
      await settle();
      expect(t.events, ['prepare write:post', 'write claim']);
      await record(outcomeKind, 'expired', d);
      await eventually(() async => t.events.contains('release 1'), 'released');
      await settle();
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
      expect(t.events.where((e) => e.startsWith('perform')), isEmpty);
    });

    test('close releases what is still held, once', () async {
      final t = startPreparing('web-1', write: refuseTakes);
      await record(decisionKind, 'allow web write:post');
      await eventually(
        () async => t.problems.any((p) => p is TakeRefused),
        'take refused',
      );
      expect(t.events.where((e) => e.startsWith('release')), isEmpty);
      await t.loop.close();
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
      await t.loop.close();
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
    });

    test('prepare throwing: reported, then prepared again', () async {
      final gate = Completer<void>();
      final t = startPreparing(
        'web-1',
        answer: (action, asked) =>
            asked == 0 ? throw const FileSystemException('gone') : null,
        wait: (_) => gate.future,
      );
      final d = await record(decisionKind, 'allow web write:post');
      await eventually(() async => t.problems.isNotEmpty, 'reported');
      expect(t.problems.single, isA<PrepareFailed>());
      expect(await chainAfter(d), isEmpty);
      expect(t.events, ['prepare write:post']);
      gate.complete();
      await chainOf(d, 2);
      expect(t.events.where((e) => e.startsWith('prepare')), hasLength(2));
      expect(t.events, contains('perform write:post this 1'));
    });

    test('prepare throwing before it returns a future: reported, then '
        'prepared again', () async {
      final events = <String>[];
      final problems = <TakeLoopProblem>[];
      final loop = PreparingDriverUnitTakeLoop<String, String, Prepared>(
        entries: TestEntries('web-1'),
        subscribe: reader.subscribe,
        write: writer.write,
        preparer: ThrowsAtOnceThenPrepares(events),
        perform: (action, _) async => Ran('did $action'),
        wait: noWait,
        onProblem: problems.add,
      );
      preparingLoops.add(loop);
      unawaited(loop.run());
      final d = await record(decisionKind, 'allow web write:post');
      final chain = await chainOf(d, 2);
      expect(chain.map((e) => e.kind), [takeKind, outcomeKind]);
      expect(problems.single, isA<PrepareFailed>());
      expect(events, ['threw', 'prepared', 'released']);
    });

    test(
      'a second close waits for what the first is still releasing',
      () async {
        final releasing = Completer<void>();
        final released = Completer<void>();
        final t = startPreparing(
          'web-1',
          write: refuseTakes,
          whileReleasing: () {
            releasing.complete();
            return released.future;
          },
        );
        await record(decisionKind, 'allow web write:post');
        await eventually(
          () async => t.problems.any((p) => p is TakeRefused),
          'take refused',
        );
        final first = t.loop.close();
        await releasing.future;
        var secondClosed = false;
        final second = t.loop.close().then((_) => secondClosed = true);
        await settle();
        expect(secondClosed, isFalse);
        released.complete();
        await first;
        await second;
        expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
      },
    );

    test('close ends a prepare still running, and releases what it answers '
        'later', () async {
      final preparing = Completer<void>();
      final late = Completer<Preparation<Prepared>>();
      final t = startPreparing(
        'web-1',
        answer: (action, asked) {
          preparing.complete();
          return late.future;
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await preparing.future;
      await t.loop.close().timeout(const Duration(seconds: 5));
      late.complete(Ready(Prepared(9)));
      await eventually(() async => t.events.contains('release 9'), 'released');
      expect(await chainAfter(d), isEmpty);
      expect(t.events, ['prepare write:post', 'release 9']);
    });

    test('its own take unreadable while performing: kept until the action '
        'ends', () async {
      final performing = Completer<void>();
      final done = Completer<void>();
      addTearDown(() {
        if (!done.isCompleted) done.complete();
      });
      final t = startPreparing(
        'web-1',
        readsTakes: false,
        whilePerforming: () {
          performing.complete();
          return done.future;
        },
      );
      await record(decisionKind, 'allow web write:post');
      await performing.future;
      await eventually(
        () async => t.problems.any((p) => p is EntryUnreadable),
        'take unreadable',
      );
      await settle();
      expect(t.events.where((e) => e.startsWith('release')), isEmpty);
      done.complete();
      await eventually(() async => t.events.contains('release 1'), 'released');
      expect(
        t.events.indexOf('release 1'),
        greaterThan(t.events.indexOf('performed write:post')),
      );
    });

    test('its own take unreadable before the write is answered: still '
        'performed with what it prepared', () async {
      late final ({
        PreparingDriverUnitTakeLoop<String, String, Prepared> loop,
        List<String> events,
        List<TakeLoopProblem> problems,
      })
      t;
      t = startPreparing(
        'web-1',
        readsTakes: false,
        // The take's answer arrives only after the subscription has shown
        // the take.
        write: (kind, body, {previous}) async {
          final result = await writer.write(kind, body, previous: previous);
          if (kind == takeKind) {
            await eventually(
              () async => t.problems.any((p) => p is EntryUnreadable),
              'take unreadable',
            );
          }
          return result;
        },
      );
      final d = await record(decisionKind, 'allow web write:post');
      await chainOf(d, 2);
      await settle();
      expect(t.events.where((e) => e.startsWith('perform')), [
        'perform write:post this 1',
        'performed write:post',
      ]);
      expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
    });

    test(
      'a read an earlier process took: performed with nothing prepared',
      () async {
        final d = await record(decisionKind, 'allow web read:page');
        final take = await record(
          takeKind,
          'web-1 ${TakeNonce.generate().hex}',
          d,
        );
        final t = startPreparing('web-1');
        await chainOf(take, 1);
        await settle();
        expect(t.events, [
          'perform read:page earlier',
          'performed read:page',
          'write outcome',
        ]);
      },
    );

    test(
      'the allow extended while preparing: released, and no take sent',
      () async {
        final preparing = Completer<void>();
        final ready = Completer<Preparation<Prepared>>();
        final t = startPreparing(
          'web-1',
          answer: (action, asked) {
            preparing.complete();
            return ready.future;
          },
        );
        final d = await record(decisionKind, 'allow web write:post');
        await preparing.future;
        await record(takeKind, 'web-2 ${TakeNonce.generate().hex}', d);
        await settle();
        ready.complete(Ready(Prepared(7)));
        await eventually(
          () async => t.events.contains('release 7'),
          'released',
        );
        await settle();
        expect(t.events, ['prepare write:post', 'release 7']);
      },
    );

    test(
      'its own take finished by another process before it acted: released',
      () async {
        var subscriptions = 0;
        StreamController<Subscribed>? first;
        final t = startPreparing(
          'web-1',
          // The first subscription shows only decisions; the second reads
          // the take and its outcome as backlog, before it has caught up.
          subscribe: ({kinds, from}) {
            if (++subscriptions > 1) {
              return reader.subscribe(kinds: kinds, from: from);
            }
            final controller = first = StreamController<Subscribed>();
            final inner = reader.subscribe(kinds: kinds, from: from).listen((
              item,
            ) {
              if (item is Entry && item.kind != decisionKind) return;
              controller.add(item);
            });
            controller.onCancel = inner.cancel;
            return controller.stream;
          },
          // The take lands, its answer is lost, and the test then finishes
          // it as another process would and ends the first subscription.
          write: (kind, body, {previous}) async {
            final result = await writer.write(kind, body, previous: previous);
            if (kind != takeKind) return result;
            if (result case Written(:final entry)) {
              await record(outcomeKind, 'finished elsewhere', entry);
              unawaited(first!.close());
            }
            return const Unanswered('answer lost');
          },
          wait: shortWait,
        );
        await record(decisionKind, 'allow web write:post');
        await eventually(
          () async => t.events.contains('release 1'),
          'released',
        );
        await settle();
        expect(t.events.where((e) => e.startsWith('release')), ['release 1']);
        expect(t.events.where((e) => e.startsWith('perform')), isEmpty);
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
              RefusedKindForUser(servingKind, UserId.parse(0)!),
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
