# [NO_READONLY_WRAPPER]

`taraz/no-readonly-wrapper` reports the built-in `Readonly` around a tuple type, or around an array type already marked `readonly`.

## [01]-[REASON]

`readonly` on the sequence states the same type in fewer tokens. A wrapped type literal stays, as `readonly` on each member grows with the member count. `typescript/array-type` reports the wrapper of a plain array type, and the plugin's config turns it on.

## [02]-[REFUSED]

```ts
type Size = Readonly<[width: number, height: number]>;
```

## [03]-[ACCEPTED]

```ts
type Size = readonly [width: number, height: number];
```

## [04]-[FIX]

`oxlint --fix` writes `readonly` on the sequence and removes the wrapper where the edit preserves comments and type precedence.
