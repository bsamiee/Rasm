# [NO_CHAINED_ASSERTION]

`taraz/no-chained-assertion` reports consecutive type assertions on one value.

## [01]-[REASON]

Intermediate assertions can hide incompatible types. A boundary decoder checks the input before a caller relies on its fields. A literal `as const` on its own preserves inference.

## [02]-[REFUSED]

```ts
const result = raw as unknown as Result;
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

const result = Schema.decodeUnknownEffect(Result)(raw);
```
