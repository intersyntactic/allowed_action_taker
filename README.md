# is_driver_unit_take_loop

Takes the airlock's allowed actions from the logbook for one driver unit,
acts on each at most once per driver process, and records its outcome.
Every driver uses it, so the subtle part is written once.

The airlock writes a decision; an allow names the driver that may carry it
out. A driver unit extends the allow with a **take** naming itself and its
driver process's **nonce**, 128 bits from a secure random source minted
when the process starts. The logbook accepts one take per allow, and after
it only the unit that took it may write the outcome:

```
decision(allow) ─ take(unit, nonce) ─ outcome
```

## Use

One `DriverUnitTakeLoop` per driver process, run for the whole of it. It
subscribes again by itself when a subscription breaks, so there is never a
reason for a second; a second in the same process, with its own nonce,
would finish the first's takes as an earlier process's.

```dart
final loop = DriverUnitTakeLoop<WebAction, WebResponses>(
  entries: webEntries,          // ReadsAndWritesTakeEntries: the bodies
  subscribe: reader.subscribe,  // a LogbookReader
  write: writer.write,          // a LogbookWriter
  perform: carryOut,            // runs the approved action
);
await loop.run();               // throws ServingRefused or ReadRefused if
                                // the logbook won't let this unit serve
                                // or read; exit and restart

// On SIGTERM: let what's in flight finish, then exit.
await loop.close();
exit(0);
```

## Closing

`close` stops subscribing and every retry, including one waiting between
attempts, and completes only once nothing is in flight: an action already
being performed runs on, and its outcome is tried once. A take that lands
after `close` is not acted on. What doesn't finish is the next driver
process's, by its standing duty. A driver awaits `close` before it exits,
or the action and its outcome die with the process.

`ReadsAndWritesTakeEntries` is where the airlock's bodies live: the entry
saying this driver process serves the driver, which decisions are allows to
this unit's driver, what this unit's take says, whether a take is this
unit's, whether an action only reads, and how an outcome is written. It
decides which driver unit "this unit" is; the loop only ever compares
nonces. Each driver writes its own, from is_airlock_api's types.

An `Exception` from `allowed` or `readTake` is reported as `EntryUnreadable`
and the entry skipped, so an allow it can't read is never taken, and one bad
entry can't end the process on every restart. `serving`, `take` and
`outcome` must not throw.

The nonce is made by the loop and can't be passed in: a take carrying it is
acted on, so a reused nonce would act on another driver process's take.

After every reconnect the loop reads the backlog before it takes or
finishes anything, as it does at start.

## Serving

`run` first writes the implementation's `serving` entry, as a root, then
subscribes. It's written once per run, not again when a subscription
reopens. Written, or already recorded: subscribe. No answer, or failed:
reported as `ServingUnanswered`, sent again with backoff, and nothing is
taken meanwhile. Refused: `run` throws `ServingRefused`, and the process
should exit. The serving body carries the driver process's id (systemd's
`INVOCATION_ID`), which a driver reads as one of its start checks; it is
not the take nonce.

## What it does with each answer

- **Written**, or **already recorded** (the same bytes, so this process's
  earlier send landed and its answer was lost): act, then write the outcome.
- **Not the tip**: another take, or the airlock's own outcome, came first.
  Drop it.
- **Refused** (expired, not the driver unit, wrong release): do nothing.
- **No answer** (including a refusal the client can't read), or **failed**:
  send again after a wait, until something extends the allow.

**The subscription settles every lost or ambiguous answer.** When a take
carrying this process's nonce appears and this process hasn't acted on it,
it acts: only this process can have sent it, and an accepted take is always
this unit's to act on. That is also how a plain lost answer resolves: once
the take shows up, the allow is extended, and the retry loop stops. So the
order in which the logbook checks a retried take never decides whether it
runs.

A take is marked as being acted on **before** the driver's `perform` is
called, so whichever of the answer and the subscription arrives first, the
action runs once. A `perform` that throws an `Exception` is recorded as
`StoppedPartway(done: null)`. One that throws an `Error`, a bug, is not
caught: the process ends, and the next driver process's standing duty
finishes the take.

Takes run concurrently, with no limit: every allow to this driver that
arrives is taken and performed at once. A driver that needs a limit applies
it inside `perform`.

Outcome writes are retried with backoff (one second, doubling, at most a
minute) until the logbook answers, the outcome appears, or the loop closes.
Already recorded counts as success; not the tip means another outcome came
first, which is as true; a refusal is reported to `onProblem` and not
retried.

## The standing duty

For the whole of its driver process, on the backlog and live, the loop
finishes any take by **this unit** carrying **another driver process's
nonce** with nothing after it:

- an action that only reads is run again, then its outcome written;
- anything else gets `StoppedPartway(done: null)` ("it may have run") and
  is never acted on.

This is safe whether or not the earlier process has ended: the duty
performs only reads, which change nothing, and "it may have run" stays true
even if the earlier process finishes and its own outcome loses the tip.

## Status

This package never depends on is_airlock_api: the bodies live in each
driver's `ReadsAndWritesTakeEntries`. It is tested against a real
is_logbook service with test bodies.
