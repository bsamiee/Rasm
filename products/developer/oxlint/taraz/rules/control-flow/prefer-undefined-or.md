# [PREFER_UNDEFINED_OR]

`taraz/prefer-undefined-or` reports a temporary `Option` around a value using `undefined` or `null` for absence.

## [01]-[REASON]

`UndefinedOr.match` and `UndefinedOr.map` operate directly on an optional value. Presence tests can compare that value directly. Immediate unwraps return the original value or normalize its absence marker. Keep each conversion's meaning of absence and evaluate a fallback only on absence.

`Option.fromNullishOr` treats both `null` and `undefined` as absent. Coalescing one into the other before conversion repeats the same decision.

## [02]-[REFUSED]

```ts
import { Option } from 'effect';

const a = Option.match(Option.fromUndefinedOr(x), { onNone, onSome });
```

## [03]-[ACCEPTED]

```ts
import { UndefinedOr } from 'effect';

const a = UndefinedOr.match(x, { onUndefined: onNone, onDefined: onSome });
```

## [04]-[FIX]

`oxlint --fix` writes the direct form and evaluates the value once. When a rewrite reads a nullable value twice, `oxlint --fix` applies only to a named value.
