# [NO_TWO_PASS_ARRAY]

`taraz/no-two-pass-array` reports copies and extra traversals when the result needs fewer passes.

## [01]-[REASON]

Sorting a copy performs a full sort to select one element. Select the extreme in one pass and retain the existing empty result. Stable sort places the first tied minimum at its head and the last tied maximum at its tail. Effect's `Array.max` keeps the first tied maximum. In-place sorting can also change what other readers see.

`Array.filterMap` maps and keeps in one pass. `Map` and `Set` already accept iterables, so an iterator can map each entry as the constructor consumes it. Keep an explicit snapshot when iteration must finish before mapping starts.

## [02]-[REFUSED]

```ts
import { Array, pipe } from 'effect';

const rows = [first, last];
Array.head(Array.sort(rows, order));
rows.toSorted(order).at(-1);
pipe(xs, Array.map(read), Array.getSomes);
new Map([...keys].map((key) => [key, key] as const));
```

## [03]-[ACCEPTED]

```ts
import { Array, Option } from 'effect';

Array.match(rows, { onEmpty: Option.none, onNonEmpty: (held) => Option.some(Array.min(held, order)) });
Array.filterMap(xs, readResult);
new Map(Iterator.from(keys).map((key) => [key, key] as const));
```
