# [NO_RANGE_BY_LAST_INDEX]

`taraz/no-range-by-last-index` reports `Array.range(0, n - 1)`.

## [01]-[REASON]

`Array.range` returns at least one element, so an empty list of length 0 yields `[0]` in place of `[]`. `Array.makeBy` fits a length known to be positive, and `globalThis.Array.from({ length })` fits any length.

## [02]-[REFUSED]

```ts
import { Array } from 'effect';

Array.range(0, list.length - 1);
```

## [03]-[ACCEPTED]

```ts
globalThis.Array.from({ length: list.length }, (_, index) => index);
```
