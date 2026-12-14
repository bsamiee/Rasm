# [NO_RANGE_BY_LAST_INDEX]

`taraz/no-range-by-last-index` reports an exclusive bound decremented for `Array.range` when the interval can be empty.

## [01]-[REASON]

`Array.range` returns its start even when the end precedes it. Iterate the keys of an existing array or construct a sequence from the interval length.

## [02]-[REFUSED]

```ts
import { Array } from 'effect';

Array.range(0, list.length - 1);
```

## [03]-[ACCEPTED]

```ts
list.keys().toArray();
```

## [04]-[FIX]

Editors suggest `[...items.keys()]` for a range from `0` over a proven array.
