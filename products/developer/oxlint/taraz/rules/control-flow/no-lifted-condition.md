# [NO_LIFTED_CONDITION]

`taraz/no-lifted-condition` reports a plain value lifted into an effect or `Option` only to be tested, and a predicate that ignores the value it tests.

## [01]-[REASON]

`Effect.when(run, Effect.succeed(ready))` builds an effect around a value the code already holds, and `Effect.succeed(value).pipe(Effect.filterOrFail(...))` lifts a value only to filter it. A ternary on the value chooses between the effects directly. A predicate ignoring its argument (`() => ready`) tests nothing about the value, so the ternary tests `ready` itself. `Effect.when` stays for a condition that is itself an effect.

## [02]-[REFUSED]

```ts
import { Effect, Option } from 'effect';

Effect.when(run, Effect.succeed(count > 1));
Effect.succeed(value).pipe(Effect.filterOrFail(isValid, () => invalid));
Option.liftPredicate(value, () => ready);
```

## [03]-[ACCEPTED]

```ts
import { Effect, Option } from 'effect';

count > 1 ? run : Effect.void;
isValid(value) ? Effect.succeed(value) : Effect.fail(invalid);
ready ? Option.some(value) : Option.none();
Effect.when(run, isReady);
```

## [04]-[FIX]

Editors offer a suggestion replacing the lifted test with its ternary.
