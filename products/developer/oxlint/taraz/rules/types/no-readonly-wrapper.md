# [NO_READONLY_WRAPPER]

`taraz/no-readonly-wrapper` reports the built-in `Readonly` around an array type or a tuple type.

## [01]-[REASON]

`readonly` on the sequence states the same type in fewer tokens. A wrapped type literal stays, as `readonly` on each member grows with the member count.

## [02]-[REFUSED]

```ts
type Words = Readonly<string[]>;
```

## [03]-[ACCEPTED]

```ts
type Words = readonly string[];
```

## [04]-[FIX]

`oxlint --fix` writes `readonly` on the sequence and removes the wrapper where the edit preserves comments and type precedence.
