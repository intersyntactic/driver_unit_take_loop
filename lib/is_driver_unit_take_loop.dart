/// Takes the flight director's allowed actions from the logbook for one
/// driver unit, acts on each at most once per driver process, and records
/// its outcome.
///
/// A decision chain runs `allow ─ take ─ outcome`. The flight director
/// writes the allow; a driver unit extends it with a take naming itself
/// and its driver process's [TakeNonce]; the logbook accepts one take per
/// allow (the tip picks it); only the unit that took it may then write the
/// outcome. One
/// [DriverUnitTakeLoop] runs for the whole of a driver process.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        Kind,
        RefusalWithoutDetail,
        RefusedHole,
        RefusedMissionEnded,
        RefusedTrajectoryClosed,
        RefusedWithoutDetail,
        SenderWritableKind,
        TakeNonce,
        WriteRefusal;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

export 'src/driver_process_entries.dart';

/// An entry to write: its kind and its body, after the logbook's header.
typedef EntryToWrite = ({SenderWritableKind kind, Uint8List body});

/// Reads and writes the flight director's decision, take and outcome
/// entries for one driver unit. Its implementation knows their bodies and
/// which unit this is; the loop knows only what each answer means.
///
/// An [Exception] from [allowed] or [readTake] is reported as
/// [EntryUnreadable] and the entry is skipped. [onlyReads] judges an
/// action [allowed] already returned, and [serving] and [take] build what
/// this unit writes: these must not throw. An [Exception] from [outcome],
/// such as an outcome whose text JSON can't carry, is reported as
/// [OutcomeUnencodable], and the loop records a fixed outcome of the same
/// truth in its place: [unencodableNothingRan] for a [NothingRan],
/// [unencodableAfterRunning] for any other. An [Error] from any of them is a
/// bug in the implementation and is not caught.
abstract interface class ReadsAndWritesTakeEntries<A, O extends Object> {
  /// The root entry saying this driver process serves this unit's driver.
  /// The loop writes it once, before it subscribes.
  EntryToWrite get serving;

  /// The kinds to subscribe to: decisions, takes and outcomes.
  Set<Kind> get kinds;

  /// The action [entry] allows this unit's driver, or null when [entry] is
  /// not an allow addressed to it.
  A? allowed(Entry entry);

  /// Whether [action] only reads, so running it twice changes nothing.
  bool onlyReads(A action);

  /// This unit's take, in the driver process [nonce] names.
  EntryToWrite take(TakeNonce nonce);

  /// [entry] read as a take: whether this unit sent it, in any driver
  /// process, and the nonce of the process that did. Null when [entry] is
  /// not a take.
  ({bool byThisUnit, TakeNonce nonce})? readTake(Entry entry);

  /// The entry recording [outcome] of [action].
  EntryToWrite outcome(A action, Outcome<O> outcome);
}

/// What [PreparesTakes.prepare] answered about one allowed action.
sealed class Preparation<P extends Object> {
  const Preparation();
}

/// Ready: the take is sent, and the action is performed with [prepared].
final class Ready<P extends Object> extends Preparation<P> {
  const Ready(this.prepared);

  final P prepared;
}

/// Not yet: the allow is left untaken, so another unit may take it, and
/// this one prepares again after a wait.
final class NotYet<P extends Object> extends Preparation<P> {
  const NotYet(this.why);

  final String why;
}

/// Refused: the take is sent and its outcome is `NothingRan(why)`; the
/// action is never performed. Only the taker may write the outcome, so the
/// trajectory learns why.
final class Refuse<P extends Object> extends Preparation<P> {
  const Refuse(this.why);

  final String why;
}

/// Prepares an allowed action before this driver process first sends its
/// take, and releases what it prepared.
///
/// [prepare] runs once per allow, before the first send, and again after
/// each [NotYet]. It may run in several units at once for the same allow,
/// so it must change nothing anyone acts on. What a [Ready] holds stays
/// held across every retry of the take, and the loop releases it exactly
/// once: when the action has been performed, before its outcome is written;
/// when the allow is extended by anything but this process's take; when the
/// take is refused because the trajectory closed, its mission ended or the
/// allow expired, since then no take of this process's can land; or at
/// close. A take refused for anything else, or given up at a hole, keeps
/// it, since an earlier send whose answer was lost may have landed.
///
/// An [Exception] from [prepare] is reported as [PrepareFailed] and
/// prepare is asked again after a wait, as after [NotYet]; one from
/// [release] is reported as [ReleaseFailed]. Closing the loop ends a
/// prepare still running, and releases a [Ready] it answers later.
abstract interface class PreparesTakes<A, P extends Object> {
  Future<Preparation<P>> prepare(A action);
  Future<void> release(P prepared);
}

/// Which driver process took the allow being performed.
sealed class WhoTook<P extends Object> {
  const WhoTook();
}

/// This process took it, after preparing [prepared]: a take that landed
/// shows the allow's trajectory was open after [prepared] was made.
final class ThisProcessTook<P extends Object> extends WhoTook<P> {
  const ThisProcessTook(this.prepared);

  final P prepared;
}

/// An earlier driver process took it and ended without an outcome, and
/// the action only reads, so it is performed again. Nothing was prepared
/// for it in this process.
final class EarlierProcessTook<P extends Object> extends WhoTook<P> {
  const EarlierProcessTook();
}

/// Something the loop could not do, handed to its `onProblem`.
sealed class TakeLoopProblem {
  const TakeLoopProblem();
}

/// The logbook answered a send of [take]'s outcome with [refusal], a
/// refusal that is final, so the outcome is not sent again. The answer is
/// about that send: an earlier send whose answer was lost may have landed.
final class OutcomeRefused extends TakeLoopProblem {
  const OutcomeRefused(this.take, this.refusal);

  final ObjectId take;
  final WriteRefusal refusal;

  @override
  String toString() => 'outcome of take ${take.hex} refused: ${refusal.why}';
}

/// The logbook answered a send of this unit's take of [decision] with
/// [refusal], a refusal that is final, so the take is not sent again. The
/// answer is about that send, not the take: an earlier send whose answer
/// was lost may have landed, and then the subscription shows the take and
/// the loop acts on it as usual.
final class TakeRefused extends TakeLoopProblem {
  const TakeRefused(this.decision, this.refusal);

  final ObjectId decision;
  final WriteRefusal refusal;

  @override
  String toString() =>
      'take of decision ${decision.hex} refused: ${refusal.why}';
}

/// This unit's take of [decision] was refused for holes, entries whose
/// bytes are lost, and was sent again for [waited] of waits across all of
/// them; the loop has stopped sending it. [hole] is the one the last
/// refusal named. Nothing had run, so a later driver process
/// may still take the allow.
final class HoleNotHealed extends TakeLoopProblem {
  const HoleNotHealed(this.decision, this.hole, this.waited);

  final ObjectId decision;
  final ObjectId hole;
  final Duration waited;

  @override
  String toString() =>
      'gave up taking decision ${decision.hex}: hole ${hole.hex} not healed '
      'in $waited';
}

/// Acting on [take] threw [exception]; its outcome says it stopped partway.
final class ActionFailed extends TakeLoopProblem {
  const ActionFailed(this.take, this.exception);

  final ObjectId take;
  final Exception exception;

  @override
  String toString() => 'acting on take ${take.hex} threw: $exception';
}

/// Recorded in place of a [NothingRan] the implementation couldn't build an
/// entry for: nothing ran, so the world is as it was.
const unencodableNothingRan = NothingRan(
  'the driver could not write why nothing ran as an entry',
);

/// Recorded in place of any other outcome the implementation couldn't build
/// an entry for: something ran, so it says only that it stopped partway.
const unencodableAfterRunning = StoppedPartway<Never>(
  why: 'the driver could not write what ran as an entry',
  done: null,
);

/// Building the entry for [take]'s outcome threw [exception]; the loop
/// records [unencodableNothingRan] or [unencodableAfterRunning] instead.
final class OutcomeUnencodable extends TakeLoopProblem {
  const OutcomeUnencodable(this.take, this.exception);

  final ObjectId take;
  final Exception exception;

  @override
  String toString() =>
      'outcome of take ${take.hex} could not be written: $exception';
}

/// Building the entry for the outcome recorded in place of [take]'s, after
/// an [OutcomeUnencodable], threw [exception] too, so nothing is recorded.
/// While this driver process lives the take has no outcome; after it ends, a
/// later one runs a read again, and records that anything else may have run.
final class OutcomeLost extends TakeLoopProblem {
  const OutcomeLost(this.take, this.exception);

  final ObjectId take;
  final Exception exception;

  /// Infra's journal check matches the start of this line, after
  /// [writeProblemToStderr]'s prefix, in every driver's unit.
  @override
  String toString() =>
      'no outcome of take ${take.hex} could be written: $exception';
}

/// An earlier driver process's [take] extends a decision this unit can't
/// read as an allow to its driver, so the loop can't say what it was.
final class TakeOfUnknownDecision extends TakeLoopProblem {
  const TakeOfUnknownDecision(this.take);

  final ObjectId take;

  @override
  String toString() => 'take ${take.hex} extends no allow this unit reads';
}

/// The implementation threw [exception] reading [entry]; the loop skips
/// it, so an allow it can't read is never taken.
final class EntryUnreadable extends TakeLoopProblem {
  const EntryUnreadable(this.entry, this.exception);

  final ObjectId entry;
  final Exception exception;

  @override
  String toString() => 'entry ${entry.hex} unreadable: $exception';
}

/// The serving entry got no answer, or failed for [why]; the loop sends it
/// again after a wait, and takes nothing until it lands.
final class ServingUnanswered extends TakeLoopProblem {
  const ServingUnanswered(this.why);

  final String why;

  @override
  String toString() => 'serving entry not answered: $why';
}

/// The logbook refused this unit's serving entry for good; [refusal] is
/// its answer. Thrown by [DriverUnitTakeLoop.run]: the process should exit.
final class ServingRefused implements Exception {
  const ServingRefused(this.refusal);

  final WriteRefusal refusal;

  @override
  String toString() => 'serving entry refused: ${refusal.why}';
}

/// The subscription ended with [failure]; the loop subscribes again.
final class ReadInterrupted extends TakeLoopProblem {
  const ReadInterrupted(this.failure);

  final ReadFailure failure;

  @override
  String toString() => 'subscription interrupted: $failure';
}

/// The subscription ended with no failure, as when the logbook restarts;
/// the loop subscribes again from [after], the last entry it saw, or from
/// the start when it has seen none.
final class SubscriptionEnded extends TakeLoopProblem {
  const SubscriptionEnded(this.after);

  final ObjectId? after;

  @override
  String toString() => switch (after) {
    final last? => 'subscription ended; subscribing again after ${last.hex}',
    null => 'subscription ended; subscribing again from the start',
  };
}

/// Preparing [decision]'s action threw [exception]; the take is not sent
/// yet, and the loop prepares again after a wait.
final class PrepareFailed extends TakeLoopProblem {
  const PrepareFailed(this.decision, this.exception);

  final ObjectId decision;
  final Exception exception;

  @override
  String toString() => 'preparing decision ${decision.hex} threw: $exception';
}

/// Prepare answered [NotYet] for [decision]'s action, for [why]; the loop
/// prepares again after a wait.
final class NotYetPrepared extends TakeLoopProblem {
  const NotYetPrepared(this.decision, this.why);

  final ObjectId decision;
  final String why;

  @override
  String toString() => 'decision ${decision.hex} not yet prepared: $why';
}

/// Releasing a prepared value threw [exception]; it is not tried again.
final class ReleaseFailed extends TakeLoopProblem {
  const ReleaseFailed(this.exception);

  final Exception exception;

  @override
  String toString() => 'releasing a prepared value threw: $exception';
}

/// Writes one entry, as [LogbookWriter.write] does: a failure is answered
/// as [WriteFailed] or [Unanswered], never thrown.
typedef WritesEntry = Future<WriteResult> Function(
  SenderWritableKind kind,
  List<int> body, {
  ObjectId? previous,
});

/// Subscribes to entries, as [LogbookReader.subscribe] does.
typedef SubscribesToEntries = Stream<Subscribed> Function({
  Set<Kind>? kinds,
  ObjectId? from,
});

/// Waits [delay], as [Future.delayed] does.
Future<void> waitFor(Duration delay) => Future<void>.delayed(delay);

/// Writes to stderr that a subscription has read its backlog, after [last],
/// the last entry seen, or before any.
void writeCaughtUpToStderr(ObjectId? last) => stderr.writeln(switch (last) {
  final seen? => 'driver unit take loop: caught up after ${seen.hex}',
  null => 'driver unit take loop: caught up, no entry seen yet',
});

/// Writes [problem] to stderr.
void writeProblemToStderr(TakeLoopProblem problem) =>
    stderr.writeln('driver unit take loop: $problem');

/// The first wait before a retry; each retry doubles it, up to [_longestWait].
const _firstWait = Duration(seconds: 1);
const _longestWait = Duration(minutes: 1);

Duration _next(Duration wait) =>
    wait * 2 > _longestWait ? _longestWait : wait * 2;

/// One allow to this unit's driver, or one take of this unit's on a
/// decision it can't read, and what has happened to it. Work in flight holds
/// the chain itself, so dropping it from the loop's maps once it closes
/// never hides an answer from that work.
final class _Chain<A, P extends Object> {
  _Chain(this.action);

  /// The allowed action; null when this unit's take extends a decision it
  /// can't read as an allow to its driver.
  final A? action;

  /// Whether something extends the allow.
  bool extended = false;

  /// This unit's take of it, in any driver process, and that process's
  /// nonce.
  ({ObjectId id, TakeNonce nonce})? take;

  /// Whether something extends that take: its outcome.
  bool finished = false;

  /// Whether this driver process has begun sending a take for it. Never
  /// reset: a take refused for good, or given up at a hole, is not sent
  /// again.
  bool taking = false;

  /// Whether this driver process has begun to act on its take or finish it.
  bool acting = false;

  /// What this process's prepare answered before it first sent a take: a
  /// [Ready] until its value is released, or a [Refuse]. Null with no
  /// preparer, before prepare answers, and once a [Ready] is released.
  Preparation<P>? preparation;

  /// Nothing more can happen to it: its take has an outcome, or something
  /// other than this unit's take extends the allow.
  bool get closed => finished || (extended && take == null);
}

/// The loop both [DriverUnitTakeLoop] and [PreparingDriverUnitTakeLoop]
/// run: with no [preparer], every take is sent as soon as it is decided on.
final class _TakeLoop<A, O extends Object, P extends Object> {
  _TakeLoop({
    required this.entries,
    required this.subscribe,
    required this.write,
    required this.perform,
    required this.preparer,
    required this.wait,
    required this.onProblem,
    required this.onCaughtUp,
    required this.giveUpOnHoleAfter,
  });

  final ReadsAndWritesTakeEntries<A, O> entries;
  final SubscribesToEntries subscribe;
  final WritesEntry write;

  /// Carries out an allowed action and says what became of it. [taken] is
  /// null with no [preparer].
  final Future<Outcome<O>> Function(A action, WhoTook<P>? taken) perform;

  final PreparesTakes<A, P>? preparer;

  /// This driver process's nonce, made here and never passed in: a take
  /// carrying it is acted on, so a reused nonce would act on another
  /// process's take.
  final TakeNonce nonce = TakeNonce.generate();

  final Future<void> Function(Duration delay) wait;
  final void Function(TakeLoopProblem problem) onProblem;

  /// Told each time a subscription, the first included, has read its
  /// backlog, with the last entry seen: the logbook is serving this unit.
  final void Function(ObjectId? last) onCaughtUp;

  /// How long one take refused for a hole is sent again, counted in the
  /// waits that followed a hole: the last is shortened to end on the limit.
  /// A hole heals only when someone resends the lost bytes, which may never
  /// happen. An outcome is sent again with no limit.
  final Duration giveUpOnHoleAfter;

  /// Chains not yet closed, by decision. A chain is dropped as it closes,
  /// so the loop holds only what is still open.
  final _chains = <ObjectId, _Chain<A, P>>{};

  /// The decision each open chain's take extends, by take.
  final _decisionOfTake = <ObjectId, ObjectId>{};

  /// How many chains the loop holds: allows not yet taken or ended, and
  /// takes of this unit's without an outcome.
  int get openChains => _chains.length;

  /// The last entry seen, to subscribe again from.
  ObjectId? _last;

  /// Whether this subscription's backlog has been read: until then nothing
  /// is taken or finished, since a later backlog entry may show it was
  /// taken or finished already. Reset at every subscribe.
  var _caughtUp = false;

  var _closed = false;

  /// The waits between retries now running, each ended at once by [close].
  /// One completer per wait, dropped when it ends, so nothing builds up
  /// across retries.
  final _pauses = <Completer<void>>{};

  /// The prepares still running, each answered null by [close]. One
  /// completer per prepare, dropped when it ends, so what it answered isn't
  /// kept.
  final _preparing = <Completer<Preparation<P>?>>{};

  /// Chains holding a [Ready] not yet released, dropped from [_chains] or
  /// not, so [close] releases every one.
  final _holding = <_Chain<A, P>>{};

  /// Takes, actions and outcome writes still running; [close] waits for
  /// them.
  final _inFlight = <Future<void>>{};

  StreamSubscription<Subscribed>? _subscription;
  Completer<void>? _ended;

  /// Waits [delay], or until [close], whichever comes first.
  Future<void> _pause(Duration delay) async {
    if (_closed) return;
    final ended = Completer<void>();
    _pauses.add(ended);
    wait(delay)
        .then(
          (_) {
            if (!ended.isCompleted) ended.complete();
          },
          onError: (Object e, StackTrace s) {
            if (!ended.isCompleted) ended.completeError(e, s);
          },
        )
        .ignore();
    try {
      await ended.future;
    } finally {
      _pauses.remove(ended);
    }
  }

  /// Runs [work] without awaiting it, and keeps it until it settles.
  void _start(Future<void> work) {
    _inFlight.add(work);
    unawaited(work.whenComplete(() => _inFlight.remove(work)));
  }

  /// Writes the serving entry, then subscribes, takes and finishes until
  /// [close]. Throws [ServingRefused] when the logbook refuses the serving
  /// entry, and [ReadRefused] when it refuses this unit's subscription,
  /// which a retry would not change; any other [ReadFailure] is reported
  /// as [ReadInterrupted], a subscription that ends without one as
  /// [SubscriptionEnded], and the loop subscribes again after a wait.
  Future<void> run() async {
    // In flight like any write, so close waits for it.
    final serving = _serve();
    _inFlight.add(serving);
    try {
      if (!await serving) return;
    } finally {
      _inFlight.remove(serving);
    }
    var delay = _firstWait;
    while (!_closed) {
      final ended = _ended = Completer<void>();
      _caughtUp = false;
      _subscription = subscribe(kinds: entries.kinds, from: _last).listen(
        (item) {
          delay = _firstWait;
          switch (item) {
            case Entry():
              _see(item);
            case CaughtUp():
              _catchUp();
          }
        },
        onError: (Object e) {
          if (!ended.isCompleted) ended.completeError(e);
        },
        onDone: () {
          if (!ended.isCompleted) ended.complete();
        },
        cancelOnError: true,
      );
      try {
        await ended.future;
        if (!_closed) onProblem(SubscriptionEnded(_last));
      } on ReadRefused {
        await close();
        rethrow;
      } on ReadFailure catch (e) {
        onProblem(ReadInterrupted(e));
      }
      if (_closed) return;
      await _pause(delay);
      delay = _next(delay);
    }
  }

  /// Stops subscribing and stops every retry, then completes once nothing
  /// is in flight. An action already being performed runs on, and its
  /// outcome is tried once; one that doesn't land is the next driver
  /// process's to finish, by its standing duty. A take that lands after
  /// this is called is not acted on: it too is the next process's. A
  /// process that exits on a signal awaits this before it exits. It never
  /// throws: a failure in flight is reported where it happened ([run]
  /// throws it, or the process ends on it).
  Future<void> close() async {
    _stop();
    await _subscription?.cancel();
    final ended = _ended;
    if (ended != null && !ended.isCompleted) ended.complete();
    await _nothingInFlight();
    // In flight too, so another close waits for them.
    _holding.toList().forEach(_releaseLater);
    await _nothingInFlight();
  }

  /// Completes once nothing is in flight, and never throws.
  Future<void> _nothingInFlight() async {
    while (_inFlight.isNotEmpty) {
      await Future.wait([
        for (final work in _inFlight.toList())
          work.then<void>((_) {}, onError: (Object _) {}),
      ]);
    }
  }

  /// Marks the loop closed and ends every wait between retries.
  void _stop() {
    _closed = true;
    for (final answered in _preparing) {
      if (!answered.isCompleted) answered.complete(null);
    }
    for (final ended in _pauses) {
      if (!ended.isCompleted) ended.complete();
    }
  }

  /// Writes the serving entry as a root, retried until the logbook answers.
  /// False when the loop closed first.
  Future<bool> _serve() async {
    final serving = entries.serving;
    var delay = _firstWait;
    while (!_closed) {
      switch (await write(serving.kind, serving.body)) {
        case Written() || AlreadyRecorded():
          return true;
        case WriteRefused(:final refusal):
          // Not close(): it waits for in-flight work, which includes this.
          // Nothing else has started yet.
          _stop();
          throw ServingRefused(refusal);
        case NotTip(:final tip):
          throw StateError(
            'the logbook answered not-the-tip (${tip.hex}) to a root entry',
          );
        case WriteFailed(:final why) || Unanswered(:final why):
          onProblem(ServingUnanswered(why));
          await _pause(delay);
          delay = _next(delay);
      }
    }
    return false;
  }

  void _see(Entry entry) {
    _last = entry.id;
    // An entry extends at most one thing the loop holds: an allow, or a
    // take of this unit's.
    final previous = entry.previous;
    final extendedAllow = previous == null ? null : _chains[previous];
    final decisionOfFinishedTake = previous == null
        ? null
        : _decisionOfTake[previous];
    extendedAllow?.extended = true;
    if (decisionOfFinishedTake != null) {
      _chains[decisionOfFinishedTake]?.finished = true;
    }
    // The implementation's reads run inside the subscription's listener,
    // where an uncaught exception would end the process, and a restart
    // would read the same entry again.
    var read = true;
    try {
      _read(entry);
    } on Exception catch (e) {
      read = false;
      onProblem(EntryUnreadable(entry.id, e));
    }
    // After the read: this unit's own take extends the allow, and keeps
    // the chain open. An entry the loop couldn't read may be this
    // process's take, so what it prepared is kept for the action, and
    // released at close if the action never comes.
    if (extendedAllow != null) {
      if (extendedAllow.take case (:final id, nonce: final takenIn)
          when id == entry.id && takenIn == nonce) {
        // This process's take: its preparation goes to the action.
      } else if (read) {
        _releaseLater(extendedAllow);
      }
      _dropIfClosed(previous!, release: read);
    }
    if (decisionOfFinishedTake != null) {
      _dropIfClosed(decisionOfFinishedTake, release: read);
    }
  }

  void _read(Entry entry) {
    if (entries.allowed(entry) case final action?) {
      _chains[entry.id] ??= _Chain(action);
      if (_caughtUp) _consider(entry.id);
      return;
    }
    final take = entries.readTake(entry);
    final decision = entry.previous;
    if (take == null || !take.byThisUnit || decision == null) return;
    final chain = _chains[decision] ??= _Chain<A, P>(null)..extended = true;
    chain.take = (id: entry.id, nonce: take.nonce);
    _decisionOfTake[entry.id] = decision;
    if (_caughtUp) _considerTake(chain);
  }

  /// Drops [decision]'s chain once nothing more can happen to it. Nothing
  /// later in the log names it: one entry extends an allow or a take, and a
  /// subscription taken up again starts after the last entry seen.
  void _dropIfClosed(ObjectId decision, {required bool release}) {
    final chain = _chains[decision];
    if (chain == null || !chain.closed) return;
    _chains.remove(decision);
    if (chain.take case (:final id, nonce: _)) _decisionOfTake.remove(id);
    if (release) _releaseLater(chain);
  }

  void _catchUp() {
    _caughtUp = true;
    onCaughtUp(_last);
    final open = _chains.entries.toList();
    for (final MapEntry(key: decision, value: chain) in open) {
      _consider(decision, chain);
    }
    for (final MapEntry(value: chain) in open) {
      if (chain.take != null) _considerTake(chain);
    }
  }

  /// Takes [decision] when nothing extends it and this process isn't
  /// already.
  void _consider(ObjectId decision, [_Chain<A, P>? known]) {
    final chain = known ?? _chains[decision];
    if (chain == null || chain.action == null) return;
    if (chain.extended || chain.taking) return;
    chain.taking = true;
    _start(_take(decision, chain));
  }

  Future<void> _take(ObjectId decision, _Chain<A, P> chain) async {
    if (preparer case final preparer?) {
      if (!await _prepare(decision, chain, preparer)) return;
    }
    final take = entries.take(nonce);
    var delay = _firstWait;
    var atHole = Duration.zero;
    while (!_closed && !chain.extended) {
      var pause = delay;
      switch (await write(take.kind, take.body, previous: decision)) {
        case Written(:final entry) || AlreadyRecorded(:final entry):
          return _act(entry, chain, takenHere: true);
        case NotTip():
          return;
        case WriteRefused(refusal: RefusedHole(:final entry)):
          final left = giveUpOnHoleAfter - atHole;
          if (left <= Duration.zero) {
            return onProblem(HoleNotHealed(decision, entry, atHole));
          }
          // Waits for holes get the whole limit, however long the backoff
          // grew before them.
          if (left < pause) pause = left;
          atHole += pause;
        case WriteFailed() ||
            Unanswered() ||
            WriteRefused(
              refusal: RefusedWithoutDetail(
                reason: RefusalWithoutDetail.takingDriverProcessAlive,
              ),
            ):
          break;
        case WriteRefused(:final refusal):
          onProblem(TakeRefused(decision, refusal));
          // The logbook answers these only for bytes it doesn't hold, on an
          // allow nothing extends, and none of them ever lifts: no take of
          // this process's can land.
          if (refusal
              case RefusedTrajectoryClosed() ||
                  RefusedMissionEnded() ||
                  RefusedWithoutDetail(reason: RefusalWithoutDetail.expired)) {
            await _release(chain);
          }
          return;
      }
      await _pause(pause);
      delay = _next(delay);
    }
  }

  /// Asks [preparer] about [chain]'s action until it answers [Ready] or
  /// [Refuse], waiting after each [NotYet] or exception. True when the take
  /// should be sent; false when the loop closed or the allow was extended,
  /// and then whatever it prepared is released. Closing ends a prepare
  /// still running: a [Ready] it answers later is released then.
  Future<bool> _prepare(
    ObjectId decision,
    _Chain<A, P> chain,
    PreparesTakes<A, P> preparer,
  ) async {
    // Only an allow this unit reads is taken, so the action is there.
    final action = chain.action;
    if (action == null) return false;
    var delay = _firstWait;
    while (!_closed && !chain.extended) {
      final answered = Completer<Preparation<P>?>();
      _preparing.add(answered);
      // Called through [Future.sync], so a throw before it returns a future
      // is an answer too.
      Future.sync(() => preparer.prepare(action))
          .then(
            (answer) => answered.isCompleted
                ? _releaseLate(answer)
                : answered.complete(answer),
            onError: (Object e, StackTrace s) {
              if (!answered.isCompleted) answered.completeError(e, s);
            },
          )
          .ignore();
      final Preparation<P>? answer;
      try {
        answer = await answered.future;
      } on Exception catch (e) {
        onProblem(PrepareFailed(decision, e));
        await _pause(delay);
        delay = _next(delay);
        continue;
      } finally {
        _preparing.remove(answered);
      }
      switch (answer) {
        case null:
          return false;
        case Ready():
          chain.preparation = answer;
          _holding.add(chain);
          if (!_closed && !chain.extended) return true;
          await _release(chain);
          return false;
        case Refuse():
          chain.preparation = answer;
          return true;
        case NotYet(:final why):
          onProblem(NotYetPrepared(decision, why));
      }
      await _pause(delay);
      delay = _next(delay);
    }
    return false;
  }

  /// Releases what [chain]'s [Ready] prepared, once: the chain forgets it
  /// before the release begins.
  Future<void> _release(_Chain<A, P> chain) async {
    final preparation = chain.preparation;
    if (preparation is! Ready<P>) return;
    chain.preparation = null;
    _holding.remove(chain);
    await _releasePrepared(preparation.prepared);
  }

  /// Releases what a prepare answered after the loop closed.
  Future<void> _releaseLate(Preparation<P> late) async {
    if (late case Ready(:final prepared)) await _releasePrepared(prepared);
  }

  Future<void> _releasePrepared(P prepared) async {
    try {
      await preparer!.release(prepared);
    } on Exception catch (e) {
      onProblem(ReleaseFailed(e));
    }
  }

  /// [_release], kept in flight so [close] waits for it.
  void _releaseLater(_Chain<A, P> chain) {
    if (chain.preparation is Ready<P>) _start(_release(chain));
  }

  /// Acts on a take of this unit's that nothing extends yet: this driver
  /// process's own, or the standing duty for another process's.
  void _considerTake(_Chain<A, P> chain) {
    final (id: take, nonce: takenIn) = chain.take!;
    if (chain.finished) return;
    if (takenIn == nonce) {
      _start(_act(take, chain, takenHere: true));
      return;
    }
    final action = chain.action;
    if (action == null) {
      if (!chain.acting) {
        chain.acting = true;
        onProblem(TakeOfUnknownDecision(take));
      }
      return;
    }
    if (entries.onlyReads(action)) {
      _start(_act(take, chain, takenHere: false));
    } else if (!chain.acting) {
      chain.acting = true;
      _start(
        _record(
          take,
          chain,
          action,
          const StoppedPartway(
            why:
                'the process that took it ended before saying what ran, so '
                'it may have run',
            done: null,
          ),
        ),
      );
    }
  }

  Future<void> _act(
    ObjectId take,
    _Chain<A, P> chain, {
    required bool takenHere,
  }) async {
    // Marked before the effect: whatever answer or entry arrives next, this
    // process acts on this chain's take once. The logbook accepts one take
    // per allow, so a chain has one. Once closed, nothing new starts.
    if (_closed || chain.acting) return;
    chain.acting = true;
    final action = chain.action;
    if (action == null) return onProblem(TakeOfUnknownDecision(take));
    final WhoTook<P>? taken;
    // What the action uses: off the chain while it runs, so nothing else
    // releases it, and released here when the action ends.
    P? inUse;
    if (preparer == null) {
      taken = null;
    } else if (!takenHere) {
      taken = EarlierProcessTook<P>();
    } else {
      switch (chain.preparation) {
        case Refuse(:final why):
          return _record(take, chain, action, NothingRan(why));
        case Ready(:final prepared):
          taken = ThisProcessTook(prepared);
          inUse = prepared;
          chain.preparation = null;
          _holding.remove(chain);
        case NotYet() || null:
          // Released already: the chain closed before this process acted,
          // so another outcome came first.
          return;
      }
    }
    Outcome<O> outcome;
    try {
      outcome = await perform(action, taken);
    } on Exception catch (e) {
      onProblem(ActionFailed(take, e));
      // Only the type: an exception's text may quote the action's input,
      // and the outcome is read by more than this process.
      outcome = StoppedPartway(
        why: 'the driver threw ${e.runtimeType}',
        done: null,
      );
    } finally {
      // Released before the outcome write, which may retry for long.
      if (inUse != null) await _releasePrepared(inUse);
    }
    await _record(take, chain, action, outcome);
  }

  /// Writes [outcome] after [take]: once, then retried until the logbook
  /// answers, the outcome appears, or the loop closes. The same bytes
  /// already recorded is success; not the tip means another outcome came
  /// first, which is as true. A refusal because the driver process that took
  /// the chain is alive, or for a hole, is retried too, with no limit: the
  /// action has run, and this process alone holds what it did. Any other
  /// refusal is final.
  Future<void> _record(
    ObjectId take,
    _Chain<A, P> chain,
    A action,
    Outcome<O> outcome,
  ) async {
    final entry = _outcomeEntry(take, action, outcome);
    if (entry == null) return;
    var delay = _firstWait;
    bool done() => _closed || chain.finished;
    while (true) {
      switch (await write(entry.kind, entry.body, previous: take)) {
        case Written() || AlreadyRecorded() || NotTip():
          return;
        case WriteFailed() ||
            Unanswered() ||
            WriteRefused(
              refusal: RefusedHole() ||
                  RefusedWithoutDetail(
                    reason: RefusalWithoutDetail.takingDriverProcessAlive,
                  ),
            ):
          break;
        case WriteRefused(:final refusal):
          return onProblem(OutcomeRefused(take, refusal));
      }
      if (done()) return;
      await _pause(delay);
      if (done()) return;
      delay = _next(delay);
    }
  }

  /// The entry recording [outcome] of [action], or of the fixed outcome of
  /// the same truth when [outcome]'s can't be built; null when neither can.
  EntryToWrite? _outcomeEntry(ObjectId take, A action, Outcome<O> outcome) {
    try {
      return entries.outcome(action, outcome);
    } on Exception catch (e) {
      onProblem(OutcomeUnencodable(take, e));
    }
    final Outcome<O> instead = switch (outcome) {
      NothingRan() => unencodableNothingRan,
      Ran() || StoppedPartway() => unencodableAfterRunning,
    };
    try {
      return entries.outcome(action, instead);
    } on Exception catch (e) {
      onProblem(OutcomeLost(take, e));
      return null;
    }
  }
}

/// Takes allowed actions for one driver unit, for the whole of its driver
/// process.
///
/// Make one per process, and [run] it until the process ends. It writes
/// the serving entry once, before it first subscribes, and takes nothing
/// until that lands. It subscribes again by itself when a subscription
/// breaks, so there is never a reason for a second: a second loop in the
/// same process, with its own nonce, would finish the first's takes as an
/// earlier driver process's.
///
/// For each allow to its driver that nothing has extended, it sends a take.
/// A take that lands is acted on once: [perform] runs, then the outcome is
/// written after the take, retried until the logbook answers. The take is
/// marked as being acted on before [perform] is called, never after.
///
/// What a take's answer means:
/// - written, or already recorded (the same bytes, so this process's
///   earlier send landed and its answer was lost): act.
/// - not the tip: another take or the flight director's outcome came
///   first. Drop it.
/// - no answer, failed, or refused because the unit's driver process that
///   took the chain is still alive: send again after a wait, until the
///   allow is extended.
/// - refused for a hole in the chain: sent again the same way, but only
///   for [giveUpOnHoleAfter] of waits, then reported as
///   [HoleNotHealed]. The hole is another entry whose stored bytes were
///   lost, as by disk damage, and it heals when anyone holding them, such
///   as a backup, sends them again: a send of the lost bytes themselves
///   heals, and is never refused for a hole.
/// - refused for any other reason: reported as [TakeRefused], and not sent
///   again.
///
/// The subscription settles every answer that was lost or ambiguous: when a
/// take with this process's nonce appears and this process hasn't acted on
/// it, it acts. Only this process can have sent that take, and an accepted
/// take is always this unit's to act on. So the order in which the logbook
/// checks a retried take never decides whether it runs.
///
/// The standing duty, for the whole process: a take by this unit from
/// another driver process, with nothing after it, is finished. A read is
/// acted on again; anything else gets `StoppedPartway(done: null)` and is
/// never acted on. This is safe whether or not that process has ended: the
/// duty performs only reads, which change nothing, and "it may have run" is
/// true even if the earlier process finishes and its own outcome loses the
/// tip.
final class DriverUnitTakeLoop<A, O extends Object> {
  DriverUnitTakeLoop({
    required this.entries,
    required this.subscribe,
    required this.write,
    required this.perform,
    this.wait = waitFor,
    this.onProblem = writeProblemToStderr,
    this.onCaughtUp = writeCaughtUpToStderr,
    this.giveUpOnHoleAfter = const Duration(days: 1),
  });

  final ReadsAndWritesTakeEntries<A, O> entries;
  final SubscribesToEntries subscribe;
  final WritesEntry write;

  /// Carries out an allowed action and says what became of it.
  final Future<Outcome<O>> Function(A action) perform;

  final Future<void> Function(Duration delay) wait;
  final void Function(TakeLoopProblem problem) onProblem;

  /// Told each time a subscription, the first included, has read its
  /// backlog, with the last entry seen: the logbook is serving this unit.
  final void Function(ObjectId? last) onCaughtUp;

  /// How long one take refused for a hole is sent again, counted in the
  /// waits that followed a hole: the last is shortened to end on the limit.
  /// A hole heals only when someone resends the lost bytes, which may never
  /// happen. An outcome is sent again with no limit.
  final Duration giveUpOnHoleAfter;

  late final _loop = _TakeLoop<A, O, Never>(
    entries: entries,
    subscribe: subscribe,
    write: write,
    perform: (action, _) => perform(action),
    preparer: null,
    wait: wait,
    onProblem: onProblem,
    onCaughtUp: onCaughtUp,
    giveUpOnHoleAfter: giveUpOnHoleAfter,
  );

  /// This driver process's nonce, made here and never passed in: a take
  /// carrying it is acted on, so a reused nonce would act on another
  /// process's take.
  TakeNonce get nonce => _loop.nonce;

  /// How many chains the loop holds: allows not yet taken or ended, and
  /// takes of this unit's without an outcome.
  int get openChains => _loop.openChains;

  /// Writes the serving entry, then subscribes, takes and finishes until
  /// [close]. Throws [ServingRefused] when the logbook refuses the serving
  /// entry, and [ReadRefused] when it refuses this unit's subscription,
  /// which a retry would not change; any other [ReadFailure] is reported
  /// as [ReadInterrupted], a subscription that ends without one as
  /// [SubscriptionEnded], and the loop subscribes again after a wait.
  Future<void> run() => _loop.run();

  /// Stops subscribing and stops every retry, then completes once nothing
  /// is in flight. An action already being performed runs on, and its
  /// outcome is tried once; one that doesn't land is the next driver
  /// process's to finish, by its standing duty. A take that lands after
  /// this is called is not acted on: it too is the next process's. A
  /// process that exits on a signal awaits this before it exits. It never
  /// throws: a failure in flight is reported where it happened ([run]
  /// throws it, or the process ends on it).
  Future<void> close() => _loop.close();
}

/// A [DriverUnitTakeLoop] that asks [preparer] about each allowed action
/// before it first sends a take, as [PreparesTakes] describes, and hands
/// [perform] what was prepared. Everything else is as [DriverUnitTakeLoop]
/// does.
///
/// A take that lands is acted on with [ThisProcessTook], unless prepare
/// answered [Refuse], when its outcome is written with no [perform]. The
/// standing duty performs a read another process took with
/// [EarlierProcessTook], and never prepares for it.
final class PreparingDriverUnitTakeLoop<A, O extends Object, P extends Object> {
  PreparingDriverUnitTakeLoop({
    required this.entries,
    required this.subscribe,
    required this.write,
    required this.preparer,
    required this.perform,
    this.wait = waitFor,
    this.onProblem = writeProblemToStderr,
    this.onCaughtUp = writeCaughtUpToStderr,
    this.giveUpOnHoleAfter = const Duration(days: 1),
  });

  final ReadsAndWritesTakeEntries<A, O> entries;
  final SubscribesToEntries subscribe;
  final WritesEntry write;
  final PreparesTakes<A, P> preparer;

  /// Carries out an allowed action, given who took it, and says what became
  /// of it.
  final Future<Outcome<O>> Function(A action, WhoTook<P> taken) perform;

  final Future<void> Function(Duration delay) wait;
  final void Function(TakeLoopProblem problem) onProblem;

  /// Told each time a subscription, the first included, has read its
  /// backlog, with the last entry seen: the logbook is serving this unit.
  final void Function(ObjectId? last) onCaughtUp;

  /// As [DriverUnitTakeLoop.giveUpOnHoleAfter].
  final Duration giveUpOnHoleAfter;

  late final _loop = _TakeLoop<A, O, P>(
    entries: entries,
    subscribe: subscribe,
    write: write,
    // The loop hands a preparing perform a WhoTook every time.
    perform: (action, taken) => perform(action, taken!),
    preparer: preparer,
    wait: wait,
    onProblem: onProblem,
    onCaughtUp: onCaughtUp,
    giveUpOnHoleAfter: giveUpOnHoleAfter,
  );

  /// As [DriverUnitTakeLoop.nonce].
  TakeNonce get nonce => _loop.nonce;

  /// As [DriverUnitTakeLoop.openChains].
  int get openChains => _loop.openChains;

  /// As [DriverUnitTakeLoop.run].
  Future<void> run() => _loop.run();

  /// As [DriverUnitTakeLoop.close], and then releases every prepared value
  /// still held.
  Future<void> close() => _loop.close();
}
