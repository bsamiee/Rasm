# [NO_DEDUPE_BY_INDEX_OF]

`taraz/no-dedupe-by-index-of` reports deduplication that searches the list for each element.

## [01]-[REASON]

`indexOf`, `lastIndexOf`, and identity or key comparisons in `findIndex` and `findLastIndex` scan the filtered array again for each element. Index stable keys once and preserve the order of the surviving occurrences.

Object identity and structural equality keep different entries. `indexOf` drops `NaN`, and a `Set` keeps one and normalizes negative zero.

## [02]-[REFUSED]

```ts
const names = ['a', 'b', 'a'];
names.filter((name, index) => names.indexOf(name) === index);
```

## [03]-[ACCEPTED]

```ts
const names = ['a', 'b', 'a'];
[...new Set(names)];
```

## [04]-[FIX]

Editors suggest `[...new Set(items)]` for `indexOf` filters. `Set` keeps the first occurrence and treats `NaN` as equal to itself.
