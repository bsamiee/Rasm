# [NO_DEDUPE_BY_INDEX_OF]

`taraz/no-dedupe-by-index-of` reports deduplication that searches the list for each element.

## [01]-[REASON]

`list.filter((each, index) => list.indexOf(each) === index)` scans the list once per element, so it runs in quadratic time, and `indexOf` never finds `NaN`, so every `NaN` drops. `Array.dedupe` keeps the first of each value in one pass, and `Array.groupBy` keeps the repeats.

## [02]-[REFUSED]

```ts
list.filter((each, index) => list.indexOf(each) === index);
```

## [03]-[ACCEPTED]

```ts
import { Array } from 'effect';

Array.dedupe(list);
```
