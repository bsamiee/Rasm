# [NO_SINGLE_USE_DECLARATION]

`taraz/no-single-use-declaration` reports a module value, one-expression function, or type read in one place, whose body belongs at its reader.

## [01]-[REASON]

Inline private declarations with one reader when their references keep their bindings. Interfaces in heritage clauses, merged declarations, recursive types, and generic conditional types retain their declarations.

Functions keep their name when their body holds steps, a decision or a callback, as a named algorithm reads better than one written inside its caller. A function that answers true or false keeps it too, since its name says what the condition means.

Moving an array, object, set, or schema into a function or loop can repeat its construction. Test tables read by `each` or `for`, named numeric constants, and annotated or checked configuration values keep their declarations.

## [02]-[REFUSED]

```ts
const LABEL = 'x';
const twice = (n: number) => n * 2;
type Size = { readonly width: number };
export const a = (size: Size) => twice(size.width) + LABEL;
```

## [03]-[ACCEPTED]

```ts
const isTall = (row: Row) => row.height > row.width * 2;
export const a = (size: { readonly width: number }) => size.width * 2 + 'x';
export const b = (rows: readonly Row[]) => rows.filter(isTall);
```

## [04]-[FIX]

`oxlint --fix` moves a plain literal into its reader. When moving a computed value, check its timing, scope, and contextual type.
