# [NO_LIFTED_CONDITION]

`taraz/no-lifted-condition` reports a held condition lifted solely to decide whether to run an effect or keep a value.

## [01]-[REASON]

`Effect.when(run, Effect.succeed(ready))` wraps the result in an `Option`. Callers that only run the effect can choose the effect or `Effect.void` directly. Applied filters can choose once on a stable flag their predicate reads independently of each item. Deferred predicates can read bindings initialized later, and general iterables can perform work during consumption. `liftPredicate` runs its predicate at once. Predicates that never read their input become ternaries under any test.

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

`oxlint --fix` writes the ternary for `Effect.when`, and for `filter` or `Option.liftPredicate` when both the condition and value are names.
