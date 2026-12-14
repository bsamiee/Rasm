# [NO_TWO_PASS_ARRAY]

`taraz/no-two-pass-array` reports copies and extra traversals when the result needs fewer passes.

## [01]-[REASON]

Sorting a copy performs a full sort to select one element. Select the extreme in one pass and retain the existing empty result. Stable sort places the first tied minimum at its head and the last tied maximum at its tail. Effect's `Array.max` keeps the first tied maximum. In-place sorting can also change what other readers see.

Consecutive native `filter` and `map` calls materialize a second array. Use a lazy iterator when the callbacks can run in sequence. Keep the intermediate result when a later callback observes the whole array or the order of effects matters.

`Array.filterMap` maps and keeps successful results in one pass. `Map` and `Set` accept mapped iterators for projections that can run during iteration. Keep a snapshot when reading the source must finish before mapping starts.

Spreading a dynamic number of arguments into `Math.min` or `Math.max` can exceed the engine's argument limit. Effect's numeric reducers preserve NaN, signed zero, and the native empty identities for numeric inputs.

Keep native traversal when either callback needs the array argument or an explicit receiver.

## [02]-[REFUSED]

```ts
import { Array, pipe } from 'effect';

const rows = [first, last];
rows.filter(keep).map(read);
Array.head(Array.sort(rows, order));
rows.toSorted(order).at(-1);
pipe(xs, Array.map(read), Array.getSomes);
Math.max(...numbers);
new Map([...keys].map((key) => [key, key] as const));
```

## [03]-[ACCEPTED]

```ts
import { Array, Number, Option } from 'effect';

rows.values().filter(keep).map(read).toArray();
Array.match(rows, { onEmpty: Option.none, onNonEmpty: (held) => Option.some(Array.min(held, order)) });
Array.filterMap(xs, readResult);
Number.ReducerMax.combineAll(numbers);
new Map(Iterator.from(keys).map((key) => [key, key] as const));
```

## [04]-[FIX]

`oxlint --fix` writes `Array.filterMap` for `Array.map` followed by `Array.getSuccesses`, and `Iterator.from` for a spread read by a `Map` or `Set` constructor. Editors suggest iterator passes for adjacent `filter` and `map` calls, as callbacks then run interleaved.
