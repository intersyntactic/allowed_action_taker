# Changelog

## 0.1.0-dev

- `AllowedActionTaker`: subscribes as a pool member, takes each allow to
  its pool with this life's `TakeNonce`, marks a take acted on before the
  effect, handles each answer to a take, runs the standing duty for an
  earlier life's takes, and retries outcome writes.
- `ReadsAndWritesTakeEntries`: the bodies, which the airlock's types will
  fill.
- `TakerProblem`s, handed to `onProblem`: an outcome refused, an action
  that threw, a take on a decision this member can't read, a subscription
  interrupted.
