# [NO_DISCARDED_BRANCH]

`taraz/no-discarded-branch` reports a synchronous callback whose computed value or lazy effect is discarded.

## [01]-[REASON]

Returning an `Effect` from a synchronous `forEach` or `tap` callback leaves it unevaluated. Compose it into the owning effect or sequence the callbacks with `Effect.forEach`. Remove unused value projections while preserving input evaluation.

## [02]-[REFUSED]

```ts
import { Effect, Function, Option } from 'effect';

Option.map(value, Function.identity);
inputs.forEach((input) => Effect.sync(() => write(input)));
```

## [03]-[ACCEPTED]

```ts
import { Effect, Option } from 'effect';

const writeAll = Effect.forEach(inputs, (input) => Effect.sync(() => write(input)), { discard: true });
Option.tap(value, notify);
```
