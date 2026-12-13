# [NO_TWO_PASS_ARRAY]

`taraz/no-two-pass-array` reports 2 passes over a list where one `Array` member makes one pass.

## [01]-[REASON]

Sorting a list to read one end costs a full sort for one element, and mapping to `Option` before `Array.getSomes` walks the list twice. `Array.min` and `Array.max` read one end with the same order in one pass, and `Array.filterMap` maps and keeps in one pass.

## [02]-[REFUSED]

```ts
import { Array, pipe } from 'effect';

Array.head(Array.sort(list, order));
list.toSorted(order).at(-1);
pipe(xs, Array.map(read), Array.getSomes);
```

## [03]-[ACCEPTED]

```ts
import { Array } from 'effect';

Array.min(list, order);
Array.max(list, order);
Array.filterMap(xs, read);
```
