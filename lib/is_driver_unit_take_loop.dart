/// Takes the airlock's allowed actions from the logbook for one driver unit,
/// acts on each at most once per driver process, and records its outcome.
///
/// A decision chain runs `allow ─ take ─ outcome`. The airlock writes the
/// allow; a driver unit extends it with a take naming itself and its driver
/// process's [TakeNonce]; the logbook accepts one take per allow (the tip
/// picks it); only the unit that took it may then write the outcome. One
/// [DriverUnitTakeLoop] runs for the whole of a driver process.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show TakeNonce;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        Kind,
        RefusalWithoutDetail,
        RefusedHole,
        RefusedWithoutDetail,
        WriteRefusal;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

/// An entry to write: its kind and its body, after the logbook's header.
typedef EntryToWrite = ({Kind kind, Uint8List body});

/// Reads and writes the airlock's decision, take and outcome entries for one
/// driver unit. Its implementation knows their bodies and which unit this
/// is; the loop knows only what each answer means.
///
/// An [Exception] from [allowed] or [readTake] is reported as
/// [EntryUnreadable] and the entry is skipped. [onlyReads] judges an
/// action [allowed] already returned, and [serving], [take] and [outcome]
/// build what this unit writes: these must not throw.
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

/// Writes one entry, as [LogbookWriter.write] does: a failure is answered
/// as [WriteFailed] or [Unanswered], never thrown.
typedef WritesEntry = Future<WriteResult> Function(
  Kind kind,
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
final class _Chain<A> {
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

  /// Nothing more can happen to it: its take has an outcome, or something
  /// other than this unit's take extends the allow.
  bool get closed => finished || (extended && take == null);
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
/// - not the tip: another take or the airlock's outcome came first. Drop it.
/// - no answer, failed, or refused because the unit's driver process that
///   took the chain is still alive: send again after a wait, until the
///   allow is extended.
/// - refused for a hole in the chain: sent again the same way, but only
///   for [giveUpOnHoleAfter] of waits, then reported as
///   [HoleNotHealed]. The hole is another entry whose bytes are lost, and
///   it heals when that entry's writer sends them again: a send of the
///   lost bytes themselves heals, and is never refused for a hole.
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
    this.giveUpOnHoleAfter = const Duration(days: 1),
  });

  final ReadsAndWritesTakeEntries<A, O> entries;
  final SubscribesToEntries subscribe;
  final WritesEntry write;

  /// Carries out an allowed action and says what became of it.
  final Future<Outcome<O>> Function(A action) perform;

  /// This driver process's nonce, made here and never passed in: a take
  /// carrying it is acted on, so a reused nonce would act on another
  /// process's take.
  final TakeNonce nonce = TakeNonce.generate();

  final Future<void> Function(Duration delay) wait;
  final void Function(TakeLoopProblem problem) onProblem;

  /// How long one take refused for a hole is sent again, counted in the
  /// waits that followed a hole: the last is shortened to end on the limit.
  /// A hole heals only when its writer resends the missing bytes, which may
  /// never happen. An outcome is sent again with no limit.
  final Duration giveUpOnHoleAfter;

  /// Chains not yet closed, by decision. A chain is dropped as it closes,
  /// so the loop holds only what is still open.
  final _chains = <ObjectId, _Chain<A>>{};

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
  /// and the loop subscribes again after a wait.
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
    try {
      _read(entry);
    } on Exception catch (e) {
      onProblem(EntryUnreadable(entry.id, e));
    }
    // After the read: this unit's own take extends the allow, and keeps
    // the chain open.
    if (extendedAllow != null) _dropIfClosed(previous!);
    if (decisionOfFinishedTake != null) _dropIfClosed(decisionOfFinishedTake);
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
    final chain = _chains[decision] ??= _Chain<A>(null)..extended = true;
    chain.take = (id: entry.id, nonce: take.nonce);
    _decisionOfTake[entry.id] = decision;
    if (_caughtUp) _considerTake(chain);
  }

  /// Drops [decision]'s chain once nothing more can happen to it. Nothing
  /// later in the log names it: one entry extends an allow or a take, and a
  /// subscription taken up again starts after the last entry seen.
  void _dropIfClosed(ObjectId decision) {
    final chain = _chains[decision];
    if (chain == null || !chain.closed) return;
    _chains.remove(decision);
    if (chain.take case (:final id, nonce: _)) _decisionOfTake.remove(id);
  }

  void _catchUp() {
    _caughtUp = true;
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
  void _consider(ObjectId decision, [_Chain<A>? known]) {
    final chain = known ?? _chains[decision];
    if (chain == null || chain.action == null) return;
    if (chain.extended || chain.taking) return;
    chain.taking = true;
    _start(_take(decision, chain));
  }

  Future<void> _take(ObjectId decision, _Chain<A> chain) async {
    final take = entries.take(nonce);
    var delay = _firstWait;
    var atHole = Duration.zero;
    while (!_closed && !chain.extended) {
      var pause = delay;
      switch (await write(take.kind, take.body, previous: decision)) {
        case Written(:final entry) || AlreadyRecorded(:final entry):
          return _act(entry, chain);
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
          return onProblem(TakeRefused(decision, refusal));
      }
      await _pause(pause);
      delay = _next(delay);
    }
  }

  /// Acts on a take of this unit's that nothing extends yet: this driver
  /// process's own, or the standing duty for another process's.
  void _considerTake(_Chain<A> chain) {
    final (id: take, nonce: takenIn) = chain.take!;
    if (chain.finished) return;
    if (takenIn == nonce) {
      _start(_act(take, chain));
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
      _start(_act(take, chain));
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

  Future<void> _act(ObjectId take, _Chain<A> chain) async {
    // Marked before the effect: whatever answer or entry arrives next, this
    // process acts on this chain's take once. The logbook accepts one take
    // per allow, so a chain has one. Once closed, nothing new starts.
    if (_closed || chain.acting) return;
    chain.acting = true;
    final action = chain.action;
    if (action == null) return onProblem(TakeOfUnknownDecision(take));
    Outcome<O> outcome;
    try {
      outcome = await perform(action);
    } on Exception catch (e) {
      onProblem(ActionFailed(take, e));
      // Only the type: an exception's text may quote the action's input,
      // and the outcome is read by more than this process.
      outcome = StoppedPartway(
        why: 'the driver threw ${e.runtimeType}',
        done: null,
      );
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
    _Chain<A> chain,
    A action,
    Outcome<O> outcome,
  ) async {
    final entry = entries.outcome(action, outcome);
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
}
