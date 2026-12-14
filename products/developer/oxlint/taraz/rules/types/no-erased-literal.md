# [NO_ERASED_LITERAL]

`taraz/no-erased-literal` preserves the inferred type of a constant object or array.

## [01]-[REASON]

Annotating a literal with `unknown` or `object` discards the fields the compiler just inferred. Use `satisfies` when a contract needs checking. An untrusted value read at runtime can still enter the program as `unknown`.

## [02]-[REFUSED]

```ts
const point: object = { x: 1, y: 2 };
const ids: unknown = [1, 2];
```

## [03]-[ACCEPTED]

```ts
const point = { x: 1, y: 2 } satisfies Point;
const ids = [1, 2];
```

## [04]-[FIX]

`oxlint --fix` removes the annotation.
