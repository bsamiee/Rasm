# [PREFER_UNDEFINED_OR]

`taraz/prefer-undefined-or` reports an `Option` built from an optional value only to be matched once.

## [01]-[REASON]

`Option.match(Option.fromUndefinedOr(x), ...)` allocates an `Option` that lives for one match. `UndefinedOr.match` folds the optional value directly. An `Option` that passes through more steps (`filter`, `map`) before its match stays.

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
