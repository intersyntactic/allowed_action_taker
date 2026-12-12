# Changelog

## Unreleased

- A take or an outcome refused for a `hole` in its chain is sent again after
  a wait, where it was dropped as final: a hole heals when its writer
  resends the missing bytes. An outcome is sent until the loop closes, since
  its action has run. A take is sent for `giveUpOnHoleAfter` of waits, a new
  constructor parameter, a day by default, then reported as `HoleNotHealed`.
- The refusals sent again are named here (`taking-driver-process-alive` and
  `hole`), not read from is_logbook_format's `WriteRefusal.retryLater`, so a
  new format version can't change what this loop resends. `not-yet` stays
  final: a take loop never writes what it refuses.
- Breaking: a send of a take answered with a final refusal is reported as
  `TakeRefused`, where it was dropped silently. `TakeRefused` and `HoleNotHealed` are new
  `TakeLoopProblem` subtypes, so an exhaustive switch over it needs both.

## 0.3.3

- Moved to is_airlock_api ^0.39.0, the airlock's crash-loop fix. This
  package uses only its `DriverProcessStopped`, which is unchanged.

## 0.3.2

- When `perform` throws, the outcome written to the logbook names only
  the exception's type (`the driver threw FileSystemException`), no longer
  its text, which may quote the action's input. `ActionFailed` still
  hands `onProblem` the whole exception, in this process.
- New: `package:is_driver_unit_take_loop/driver_process_stopped.dart`,
  the driver unit's stop hook, the same as 0.2.3's on this line. Its
  `main` writes `driver-process-stopped` (is_airlock_api's
  `DriverProcessStopped`) for `DRIVER_NAME`, the run in `INVOCATION_ID`
  and systemd's `SERVICE_RESULT`, to `LOGBOOK_WRITE_SOCKET`. A result not
  in systemd's form is recorded as `unknown`. A send with no answer, a
  failed one, or a refusal that may heal is sent again, four times with
  7.5 seconds of waits between. With is_logbook_client's 10-second answer
  timeout on each of the five sends, the hook can take 57.5 seconds, so
  the unit's `TimeoutStopSec` must allow that. Exits 0 once recorded, 1
  when the logbook doesn't record it, and 78, before sending anything,
  when `DRIVER_NAME`, `INVOCATION_ID` or `LOGBOOK_WRITE_SOCKET` is
  missing, empty or malformed (the socket must be an absolute path with no
  NUL that fits `sun_path`: 107 bytes on Linux, 103 on macOS), or
  `SERVICE_RESULT` is missing or empty. A driver ships it as its own
  `bin/stopped.dart`:
  `export 'package:is_driver_unit_take_loop/driver_process_stopped.dart'
  show main;`, and its unit runs that as `ExecStopPost=`.
- Depends on is_airlock_api ^0.38.0 and is_logbook_format ^0.5.2.

## 0.3.1

- Moved to is_driver_version_check ^0.5.0, so a driver that reads its own
  version with the new `UnitName` (the whole service name, and suit
  drivers under `intersyntactic.slice`) can use this loop too. The loop
  uses only its `TakeNonce`, which is unchanged.
- Tests run against is_logbook ^0.11.0.

## 0.3.0

- Moved to is_outcome_vocabulary ^0.3.0 and is_logbook_client ^0.12.0,
  which bring checked_json ^0.6.0.
- Breaking: `DriverUnitTakeLoop` and `ReadsAndWritesTakeEntries` take
  `O extends Object`, as is_outcome_vocabulary's `Outcome` now does. An
  outcome's output type can't be nullable.
- The standing duty's `StoppedPartway` with what was done unknown is now
  written with no `done` key, where it was `done: null`. That's
  is_outcome_vocabulary 0.3.0's `toJson`, for a driver whose `outcome`
  uses it.

## 0.2.1

- A take or an outcome refused `taking-driver-process-alive` is sent again
  after a wait, the same as one with no answer: another driver process of
  the unit holds the chain and is still alive, and the logbook accepts the
  write once that process has ended. A take stops being retried once the
  allow is extended. Every other refusal is still final.
- Each wait between retries now ends by its own completer. Before, every
  retry added a listener to a future that completes only at `close`, so
  listeners built up for the whole driver process during a long outage.

## 0.2.0

- Renamed from is_allowed_action_taker. `AllowedActionTaker` is now
  `DriverUnitTakeLoop`, `TakerProblem` is `TakeLoopProblem`, and
  `readTake`'s `byThisMember` is `byThisUnit`. The library is
  `package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart`. Nothing
  keeps the old names.
- The words follow: a pool is a driver, a pool member is a driver unit,
  and one run of a unit is a driver process.
- The loop drops what it holds for a chain once nothing more can happen to
  it: its take has an outcome, or another unit's take or the airlock's
  outcome extends the allow. It holds nothing for entries that aren't this
  unit's. `openChains` says how many it still holds.
- On is_driver_version_check ^0.4.0 (was is_driver_release_check; its
  `TakeNonce` is unchanged), is_logbook_client ^0.11.0 and
  is_logbook_format ^0.5.0.

## 0.1.0

- `AllowedActionTaker`: writes the pool's serving entry once, as a root,
  before it first subscribes, and takes nothing until it lands; then
  subscribes as a pool member, takes each allow to its pool with this
  life's `TakeNonce` (made by the taker, never passed in), marks a take
  acted on before the effect, handles each answer to a take, runs the
  standing duty for an earlier life's takes, and retries outcome writes.
  After every reconnect it reads the backlog before taking anything.
- `close()`: stops every retry, including one waiting between attempts,
  and completes only once nothing is in flight, never throwing. An action
  already running finishes and its outcome is tried once; a take answered
  after `close()` is not acted on. Await it before exiting.
- `ReadsAndWritesTakeEntries`: the bodies, including `serving`. Each driver
  writes its own from is_airlock_api's types; this package doesn't depend
  on it.
- `ServingRefused`, thrown by `run` when the logbook refuses the serving
  entry.
- `TakerProblem`s, handed to `onProblem`: the serving entry unanswered, an
  entry the implementation threw on reading (`EntryUnreadable`, skipped),
  an outcome refused, an action that threw, a take on a decision this
  member can't read, a subscription interrupted.
- On is_logbook_client ^0.10.0, is_logbook_format ^0.3.0 and
  is_driver_release_check ^0.3.2.
