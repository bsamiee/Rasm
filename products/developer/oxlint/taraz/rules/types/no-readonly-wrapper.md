# [NO_READONLY_WRAPPER]

`taraz/no-readonly-wrapper` reports `Readonly<{ … }>` around an object type literal.

## [01]-[REASON]

`readonly` on each member states the same type in place, and hovers and errors print it without the wrapper. `Readonly` over a named type (`Readonly<Record<string, number>>`) stays.

## [02]-[REFUSED]

```ts
type A = Readonly<{ a: string; readonly b: number }>;
```

## [03]-[ACCEPTED]

```ts
type A = { readonly a: string; readonly b: number };
```

## [04]-[FIX]

`oxlint --fix` writes `readonly` on each member and removes the wrapper.
