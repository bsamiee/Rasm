# [NO_LIFTED_CONDITION]

`taraz/no-lifted-condition` reports an already-held condition lifted solely to decide whether to run an effect or keep a value.

## [01]-[REASON]

`Effect.when(run, Effect.succeed(ready))` wraps the result in an `Option`. A caller that only runs the effect can choose the effect or `Effect.void` directly. A filtering predicate that ignores its input and returns a stable flag can choose on that flag once. Preserve eager evaluation of any input expression and the scope of deferred predicates.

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
