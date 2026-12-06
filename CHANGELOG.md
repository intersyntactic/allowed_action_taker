# Changelog

## 0.1.0

- `AllowedActionTaker`: writes the pool's serving entry once, as a root,
  before it first subscribes, and takes nothing until it lands; then
  subscribes as a pool member, takes each allow to its pool with this
  life's `TakeNonce`, marks a take acted on before the effect, handles each
  answer to a take, runs the standing duty for an earlier life's takes, and
  retries outcome writes.
- `ReadsAndWritesTakeEntries`: the bodies, including `serving`. Each driver
  writes its own from is_airlock_api's types; this package doesn't depend
  on it.
- `ServingRefused`, thrown by `run` when the logbook refuses the serving
  entry.
- `TakerProblem`s, handed to `onProblem`: the serving entry unanswered, an
  outcome refused, an action that threw, a take on a decision this member
  can't read, a subscription interrupted.
- On is_logbook_client ^0.10.0, is_logbook_format ^0.3.0 and
  is_driver_release_check ^0.3.2.
