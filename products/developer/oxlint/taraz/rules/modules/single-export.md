# [SINGLE_EXPORT]

`taraz/single-export` reports a module exporting more than one name.

## [01]-[REASON]

One export per module keeps each concept at one import path, and further names become members of that concept or stay private. A type and a value sharing a concept count as one, and schema classes declare both at once.

## [02]-[REFUSED]

```ts
const a = 1;
export const b = 2;
export { a };
```

## [03]-[ACCEPTED]

```ts
const a = 1;
export const b = { a, value: 2 } as const;
```
