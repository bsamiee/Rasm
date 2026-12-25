# [NO_LIFTED_CONDITION]

`taraz/no-lifted-condition` reports an already-held condition lifted solely to decide whether to run an effect or keep a value.

## [01]-[REASON]

`Effect.when(run, Effect.succeed(ready))` wraps the result in an `Option`. A caller that only runs the effect can choose the effect or `Effect.void` directly. An applied filter can choose once on a stable flag its predicate reads independently of each item. A deferred predicate can read a binding initialized later, and a general iterable can perform work while it is consumed. `liftPredicate` runs its predicate at once, so one that never reads its input is a ternary under any test.

## [02]-[REFUSED]

```ts
import { Effect, Option } from 'effect';

yield* Effect.when(run, Effect.succeed(count > 1));
Option.liftPredicate(value, () => ready);
```

## [03]-[ACCEPTED]

```ts
import { Effect, Option } from 'effect';

yield* (count > 1 ? run : Effect.void);
ready ? Option.some(value) : Option.none();
Effect.when(run, isReady);
```

## [04]-[FIX]

`oxlint --fix` writes the ternary when the condition and the value it guards are both names.
