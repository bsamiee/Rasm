# [PREFER_UNDEFINED_OR]

`taraz/prefer-undefined-or` reports a temporary `Option` around a value already using `undefined` or `null` for absence.

## [01]-[REASON]

`UndefinedOr.match` and `UndefinedOr.map` operate directly on an optional value. A presence test can compare that value directly. An immediate unwrap returns the original value or normalizes its absence marker. Keep each conversion’s meaning of absence and evaluate a fallback only on absence.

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
