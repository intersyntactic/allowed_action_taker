# is_allowed_action_taker

Takes the airlock's allowed actions from the logbook for one member of a
driver pool, acts on each at most once per process life, and records its
outcome. Every driver uses it, so the subtle part is written once.

The airlock writes a decision; an allow names the pool that may carry it
out. A pool member extends the allow with a **take** naming itself and its
process life's **nonce**, 128 bits from a secure random source minted when
the process starts. The logbook accepts one take per allow, and after it
only the taker may write the outcome:

```
decision(allow) ─ take(member, nonce) ─ outcome
```

## Use

One `AllowedActionTaker` per process, run for the process's whole life. It
subscribes again by itself when a subscription breaks, so there is never a
reason for a second; a second in the same process, with its own nonce, would
finish the first's takes as an earlier life's.

```dart
final taker = AllowedActionTaker<WebAction, WebResponses>(
  entries: webEntries,          // ReadsAndWritesTakeEntries: the bodies
  subscribe: reader.subscribe,  // a LogbookReader
  write: writer.write,          // a LogbookWriter
  perform: carryOut,            // runs the approved action
);
await taker.run();              // throws ServingRefused or ReadRefused if
                                // the logbook won't let this member serve
                                // or read; exit and restart

// On SIGTERM: let what's in flight finish, then exit.
await taker.close();
exit(0);
```

## Closing

`close` stops subscribing and every retry, including one waiting between
attempts, and completes only once nothing is in flight: an action already
being performed runs on, and its outcome is tried once. A take that lands
after `close` is not acted on. What doesn't finish is the next life's, by
its standing duty. A driver awaits `close` before it exits, or the action
and its outcome die with the process.

`ReadsAndWritesTakeEntries` is where the airlock's bodies live: the entry
saying this run serves the pool, which decisions are allows to this
member's pool, what this member's take says, whether a take is this
member's, whether an action only reads, and how an outcome is written. It
decides who "this member" is (its unit); the taker only ever compares
nonces. Each driver writes its own, from is_airlock_api's types.

An `Exception` from `allowed` or `readTake` is reported as `EntryUnreadable`
and the entry skipped, so an allow it can't read is never taken, and one bad
entry can't end the process on every restart. `serving`, `take` and
`outcome` must not throw.

The nonce is made by the taker and can't be passed in: a take carrying it is
acted on, so a reused nonce would act on another life's take.

After every reconnect the taker reads the backlog before it takes or
finishes anything, as it does at start.

## Serving

`run` first writes the implementation's `serving` entry, as a root, then
subscribes. It's written once per run, not again when a subscription
reopens. Written, or already recorded: subscribe. No answer, or failed:
reported as `ServingUnanswered`, sent again with backoff, and nothing is
taken meanwhile. Refused: `run` throws `ServingRefused`, and the process
should exit. The serving body carries the unit's run (systemd's
`INVOCATION_ID`), which a driver reads as one of its start checks; it is
not the take nonce.

## What it does with each answer

- **Written**, or **already recorded** (the same bytes, so this life's
  earlier send landed and its answer was lost): act, then write the outcome.
- **Not the tip**: another take, or the airlock's own outcome, came first.
  Drop it.
- **Refused** (expired, not the slot, wrong release): do nothing.
- **No answer** (including a refusal the client can't read), or **failed**:
  send again after a wait, until something extends the allow.

**The subscription settles every lost or ambiguous answer.** When a take
carrying this life's nonce appears and this life hasn't acted on it, it
acts: only this life can have sent it, and an accepted take is always this
member's to act on. That is also how a plain lost answer resolves: once the
take shows up, the allow is extended, and the retry loop stops. So the order
in which the logbook checks a retried take never decides whether it runs.

A take is marked as being acted on **before** the driver's `perform` is
called, so whichever of the answer and the subscription arrives first, the
action runs once. A `perform` that throws an `Exception` is recorded as
`StoppedPartway(done: null)`. One that throws an `Error`, a bug, is not
caught: the process ends, and the next life's standing duty finishes the
take.

Takes run concurrently, with no limit: every allow to this pool that
arrives is taken and performed at once. A driver that needs a limit applies
it inside `perform`.

Outcome writes are retried with backoff (one second, doubling, at most a
minute) until the logbook answers, the outcome appears, or the taker
closes. Already recorded counts as success; not
the tip means another outcome came first, which is as true; a refusal is
reported to `onProblem` and not retried.

## The standing duty

For its whole life, on the backlog and live, the taker finishes any take by
**this member** carrying **another life's nonce** with nothing after it:

- an action that only reads is run again, then its outcome written;
- anything else gets `StoppedPartway(done: null)` ("it may have run") and
  is never acted on.

This is safe whether or not the earlier life has ended: the duty performs
only reads, which change nothing, and "it may have run" stays true even if
the earlier life finishes and its own outcome loses the tip.

## Status

This package never depends on is_airlock_api: the bodies live in each
driver's `ReadsAndWritesTakeEntries`. It is tested against a real
is_logbook service with test bodies.
