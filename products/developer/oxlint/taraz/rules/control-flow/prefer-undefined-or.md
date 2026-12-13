# [PREFER_UNDEFINED_OR]

`taraz/prefer-undefined-or` reports a temporary `Option` around a value already using `undefined` or `null` for absence.

## [01]-[REASON]

`UndefinedOr.match` and `UndefinedOr.map` operate directly on an optional value. Extracting the value immediately after wrapping it is an identity or a nullish fallback, depending on which absence markers each step accepts.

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
