# [NO_READONLY_WRAPPER]

`taraz/no-readonly-wrapper` reports the built-in `Readonly` around a type literal containing only data properties or index signatures, an array type, or a tuple type.

## [01]-[REASON]

`readonly` on each data member or sequence states the same type directly. The mapped type can change method writability or omit call and construct signatures, so types with those members retain their wrapper.

## [02]-[REFUSED]

```ts
type A = Readonly<{ a: string; readonly b: number }>;
```

## [03]-[ACCEPTED]

```ts
type A = { readonly a: string; readonly b: number };
```

## [04]-[FIX]

`oxlint --fix` writes `readonly` on each member or sequence and removes the wrapper where the edit preserves comments and type precedence.
