# [NO_TWO_PASS_ARRAY]

`taraz/no-two-pass-array` reports sorted copies, spreads and conversions a collection member makes unnecessary.

## [01]-[REASON]

Sorting a copy performs a full sort to select one element. Select the extreme in one pass and retain the existing empty result. Stable sort places the first tied minimum at its head and the last tied maximum at its tail. Effect's `Array.max` keeps the first tied maximum. In-place sorting can also change what other readers see.

`Array.filterMap` maps and keeps successful results in one call. A projection that already gives an `Option` collects through `Array.getSomes`, as turning it into a `Result` for `Array.filterMap` allocates a second wrapper per item and takes more time on lists up to thousands of items.

Spreading a dynamic number of arguments into `Math.min` or `Math.max` can exceed the engine's argument limit. Effect's numeric reducers preserve NaN, signed zero, and the native empty identities for numeric inputs.

On an array, `flat()` removes one level without calling an identity function for every item. Iterator helpers have different semantics. An iterator's `flatMap` consumes each returned iterable lazily and has no `flat` counterpart.

## [02]-[REFUSED]

```ts
import { Array, Function, Result } from 'effect';

const rows = [first, last];
rows.flatMap((row) => row);
Array.head(Array.sort(rows, order));
rows.toSorted(order).at(-1);
Array.filterMap(xs, (x) => Result.fromOption(read(x), Function.constVoid));
Math.max(...numbers);
```

## [03]-[ACCEPTED]

```ts
import { Array, Number, Option } from 'effect';

rows.flat();
rows.values().flatMap((row) => row);
Array.match(rows, { onEmpty: Option.none, onNonEmpty: (held) => Option.some(Array.min(held, order)) });
Array.getSomes(Array.map(xs, read));
Array.filterMap(xs, readResult);
Number.ReducerMax.combineAll(numbers);
```

## [04]-[FIX]

`oxlint --fix` writes `Array.filterMap` for `Array.map` followed by `Array.getSuccesses`, and `Array.getSomes` for an `Option` turned into a dropped `Result`.
