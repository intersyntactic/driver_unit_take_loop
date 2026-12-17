// The decision chain with the logbook's real kinds: the flight director's
// allow, a driver user's `take`, and its `outcome-of-proposed-action`,
// through a real logbook service whose sender table has no `extends:` line
// for any of them. Who sends, and the driver process each take comes from,
// are what the kernel would say, read from a fake as is_logbook's own tests
// do.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show DriverVersion;
import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        AllowHead,
        DecisionBody,
        DriverName,
        Kind,
        RefusalWithoutDetail,
        RefusedHole,
        RefusedWithoutDetail,
        SenderWritableKind,
        TakeBody,
        TakeNonce,
        UserId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';
import 'package:test/test.dart';

Uint8List bytesOf(String s) => utf8.encode(s);

final proposed = Kind.parse('proposed')!;

const loopUser = 5001, flightDirector = 5002, web = 5003;

/// Shaped like production's: each sender's kinds, the web driver's user in
/// its unit, and no `extends:` line.
const table =
    '$loopUser users-assigned-to-trajectory proposed\n'
    '$flightDirector flight-director-decision-on-action '
    'outcome-of-proposed-action driver-version-expected\n'
    '$web driver-process-serving driver-process-stopped take '
    'outcome-of-proposed-action\n'
    'reads: $flightDirector *\n'
    'driver: web $web=web-driver.service\n';

final webDriver = DriverName.parse('web')!;

/// The `valid-until` of every allow here; the logbook's clock is before it.
final validUntil = DateTime.utc(2026, 12, 18);

/// The web driver's decision, take and outcome entries, with their real
/// kinds and bodies. An allow's action is the flight director's bytes after
/// its head; an outcome is its JSON.
final class RealEntries implements ReadsAndWritesTakeEntries<String, String> {
  RealEntries(this.user, this.run);

  /// The uid this unit's driver user writes as.
  final UserId user;
  final UnitRun run;

  @override
  EntryToWrite get serving => (
    kind: Kind.driverProcessServing,
    body: OtherDriverProcessServing.of(webDriver, run)!.toEntryBody(),
  );

  @override
  Set<Kind> get kinds => {
    Kind.flightDirectorDecisionOnAction,
    Kind.take,
    Kind.outcomeOfProposedAction,
  };

  @override
  String? allowed(Entry entry) {
    if (entry.kind != Kind.flightDirectorDecisionOnAction) return null;
    final decision =
        DecisionBody.parse(entry.body) ??
        (throw const FormatException('not a decision'));
    return switch (decision.head) {
      AllowHead(:final driver) when driver == webDriver => utf8.decode(
        decision.rest,
      ),
      _ => null,
    };
  }

  @override
  bool onlyReads(String action) => action.startsWith('read:');

  @override
  EntryToWrite take(TakeNonce nonce) =>
      (kind: Kind.take, body: TakeBody(user, nonce).encode());

  @override
  ({bool byThisUnit, TakeNonce nonce})? readTake(Entry entry) {
    if (entry.kind != Kind.take) return null;
    final take =
        TakeBody.parse(entry.body) ??
        (throw const FormatException('not a take'));
    return (byThisUnit: take.user == user, nonce: take.nonce);
  }

  @override
  EntryToWrite outcome(String action, Outcome<String> outcome) => (
    kind: Kind.outcomeOfProposedAction,
    body: bytesOf(jsonEncode(outcome.toJson((o) => o))),
  );
}

/// A driver process that stays alive.
final class FakeProcess implements DriverProcess {
  FakeProcess(this.pid);

  final int pid;

  @override
  ProcessLife life() => Alive(pid);

  @override
  void close() {}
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

void main() {
  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  DriverUnitTakeLoop<String, String>? loop;

  /// The user on the other end of the next connection. The service reads it
  /// as each connection opens, so [as] lets one connection open at a time.
  var user = loopUser;

  /// The version the web driver's process runs.
  var running = 'a' * 40;

  var connections = Future<void>.value();

  /// Runs [connect] as [who], once every earlier connection has been
  /// answered or, for a subscription, has seen its first item.
  Future<T> as<T>(int who, Future<T> Function() connect) {
    final result = connections.then((_) {
      user = who;
      return connect();
    });
    connections = result.then((_) {}, onError: (_) {});
    return result;
  }

  DriverVersion versionOf(String sha) => DriverVersion.parse(
    '0::/system.slice/system-version_${sha}_${'c' * 12}.slice/'
    'web-driver.service',
  )!;

  Future<void> startService() async {
    service = await LogbookService.start(
      Logbook.open(Directory('${dir.path}/j'))!,
      SenderTable.parse(
        bytesOf(table),
        uidOf: (name) => UserId.parse(int.parse(name)),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
      uidOf: (name) => UserId.parse(int.parse(name)),
      socketUserReader: SocketUserReader(
        kernel: Kernel.linux,
        readOption: (_, _) =>
            Uint8List(12)..buffer.asByteData().setUint32(4, user, Endian.host),
        overflowUid: () => 65534,
      ),
      readDriverProcess: (_) => user == web
          ? DriverProcessRead.of(FakeProcess(100), versionOf(running))!
          : const DriverProcessUnread(.notInAVersionSlice),
      now: () => validUntil.subtract(const Duration(minutes: 1)),
    );
  }

  Future<ObjectId> record(
    int who,
    SenderWritableKind kind,
    List<int> body, [
    ObjectId? previous,
  ]) async => switch (await as(
    who,
    () => writer.write(kind, body, previous: previous),
  )) {
    Written(:final entry) => entry,
    final other => throw StateError('$other'),
  };

  /// The bytes of a `driver-version-expected` for web running [sha].
  List<int> expecting(String sha) =>
      bytesOf('driver web\nversion $sha-${'c' * 12}\n');

  late ObjectId expectedA, proposal;

  setUp(() async {
    user = loopUser;
    running = 'a' * 40;
    connections = Future<void>.value();
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('rt');
    Directory('${dir.path}/j').createSync();
    await startService();
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
    final assigned = await record(
      loopUser,
      Kind.usersAssignedToTrajectory,
      bytesOf(
        '{"trajectory":"${'a1' * 32}","mission":"${'b1' * 32}",'
        '"loopUser":"$loopUser","suit":"5004"}',
      ),
    );
    proposal = await record(loopUser, proposed, bytesOf('post it'), assigned);
    expectedA = await record(
      flightDirector,
      Kind.driverVersionExpected,
      expecting('a' * 40),
    );
  });

  tearDown(() async {
    await loop?.close();
    loop = null;
    await service.close();
    dir.deleteSync(recursive: true);
  });

  /// The flight director's allow of [action] to web, on the proposal.
  Future<ObjectId> allow(String action) => record(
    flightDirector,
    Kind.flightDirectorDecisionOnAction,
    DecisionBody(
      proposal,
      AllowHead(webDriver, validUntil, reads: {}),
      bytesOf(action),
    ).encode(),
  );

  /// The web driver's subscription, opened as its user.
  Stream<Subscribed> subscribeAsWeb({Set<Kind>? kinds, ObjectId? from}) {
    final items = StreamController<Subscribed>();
    StreamSubscription<Subscribed>? inner;
    items.onCancel = () => inner?.cancel();
    unawaited(
      as(web, () {
        final opened = Completer<void>();
        void open() {
          if (!opened.isCompleted) opened.complete();
        }

        inner = reader
            .subscribe(kinds: kinds, from: from)
            .listen(
              (item) {
                open();
                items.add(item);
              },
              onError: (Object e, StackTrace s) {
                open();
                items.addError(e, s);
              },
              onDone: () {
                open();
                unawaited(items.close());
              },
            );
        return opened.future;
      }),
    );
    return items.stream;
  }

  /// What one test loop did, and every answer to its writes.
  ({
    DriverUnitTakeLoop<String, String> loop,
    List<String> performed,
    List<TakeLoopProblem> problems,
    List<WriteResult> answers,
  })
  start({Future<void> Function(Duration delay)? wait}) {
    final performed = <String>[];
    final problems = <TakeLoopProblem>[];
    final answers = <WriteResult>[];
    final started = loop = DriverUnitTakeLoop<String, String>(
      entries: RealEntries(UserId.parse(web)!, UnitRun.parse('d4' * 16)!),
      subscribe: subscribeAsWeb,
      write: (kind, body, {previous}) async {
        final answer = await as(
          web,
          () => writer.write(kind, body, previous: previous),
        );
        answers.add(answer);
        return answer;
      },
      perform: (action) async {
        performed.add(action);
        return Ran('did $action');
      },
      wait: wait ?? (_) async {},
      onProblem: problems.add,
    );
    unawaited(started.run());
    return (
      loop: started,
      performed: performed,
      problems: problems,
      answers: answers,
    );
  }

  /// The entries after [start] on its chain, oldest first, read as the
  /// flight director.
  Future<List<Entry>> chainAfter(ObjectId start) =>
      as(flightDirector, () async {
        final chain = <Entry>[];
        var at =
            await reader.tip(start) ??
            (throw StateError('$start is in no chain'));
        while (at != start) {
          final entry = (await reader.get(at) as GotEntry).entry;
          chain.insert(0, entry);
          at = entry.previous!;
        }
        return chain;
      });

  Future<List<Entry>> chainOf(ObjectId start, int length) async {
    late List<Entry> chain;
    await eventually(
      () async => (chain = await chainAfter(start)).length >= length,
      '$length entries after ${start.hex}',
    );
    return chain;
  }

  test('a real take of an allow lands, is acted on once, and its outcome '
      'follows it', () async {
    final d = await allow('write:post');
    final t = start();
    final chain = await chainOf(d, 2);
    expect(chain.map((e) => e.kind), [Kind.take, Kind.outcomeOfProposedAction]);
    expect(
      TakeBody.parse(chain[0].body),
      TakeBody(UserId.parse(web)!, t.loop.nonce),
    );
    final outcome = Outcome.fromJson(
      JsonValue.parse(jsonDecode(utf8.decode(chain[1].body))),
      (output) => output.asString(),
    );
    expect((outcome as Ran<String>).output, 'did write:post');
    await settle();
    expect(t.performed, ['write:post']);
    expect(t.problems, isEmpty);
  });

  test('a take from a process at the wrong version is refused for good, '
      'and nothing runs', () async {
    running = 'b' * 40;
    final d = await allow('write:post');
    final t = start();
    await eventually(() async => t.problems.isNotEmpty, 'the take is refused');
    expect(t.problems, [
      isA<TakeRefused>()
          .having((p) => p.decision, 'decision', d)
          .having(
            (p) => p.refusal,
            'refusal',
            const RefusedWithoutDetail(RefusalWithoutDetail.wrongVersion),
          ),
    ]);
    await settle();
    expect(t.performed, isEmpty);
    expect(await chainAfter(d), isEmpty);
  });

  test('a take meeting a hole is sent again until the hole heals, then '
      'acted on', () async {
    final expectB = expecting('b' * 40);
    final b = await record(
      flightDirector,
      Kind.driverVersionExpected,
      expectB,
      expectedA,
    );
    final d = await allow('write:post');
    // The entry expecting b loses its bytes, so the version web must run is
    // unknown until they are sent again.
    File('${dir.path}/j/objects/${b.hex.substring(0, 2)}/${b.hex.substring(2)}')
        .deleteSync();
    await service.close();
    await startService();
    running = 'b' * 40;
    final t = start(
      wait: (_) => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await eventually(
      () async => t.answers.whereType<WriteRefused>().any(
        (r) => r.refusal == RefusedHole(b),
      ),
      'the take is refused for the hole',
    );
    expect(t.performed, isEmpty);
    // Anyone holding the lost bytes heals the hole by sending them again.
    expect(
      await as(
        flightDirector,
        () => writer.write(
          Kind.driverVersionExpected,
          expectB,
          previous: expectedA,
        ),
      ),
      isA<Written>().having((w) => w.entry, 'entry', b),
    );
    final chain = await chainOf(d, 2);
    expect(chain.map((e) => e.kind), [Kind.take, Kind.outcomeOfProposedAction]);
    expect(t.performed, ['write:post']);
    expect(t.problems, isEmpty);
  });
}
