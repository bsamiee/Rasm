# [NO_DISCARDED_BRANCH]

`taraz/no-discarded-branch` reports a match or projection in statement position, which drops its value or lazy effect.

## [01]-[REASON]

Dropping the result of a projection leaves an `Effect` built in one arm unevaluated. Compose it into the owning effect. Remove unused value projections while preserving input evaluation. `typescript/strict-void-return` reports an `Effect` returned to a callback typed `void`.

## [02]-[REFUSED]

```ts
import { Effect, Function, Option } from 'effect';

Option.map(value, Function.identity);
Option.match(value, { onNone: () => undefined, onSome: (held) => Effect.sync(() => write(held)) });
```

## [03]-[ACCEPTED]

```ts
import { Effect, Option } from 'effect';

yield* Option.match(value, { onNone: () => Effect.void, onSome: (held) => Effect.sync(() => write(held)) });
```
