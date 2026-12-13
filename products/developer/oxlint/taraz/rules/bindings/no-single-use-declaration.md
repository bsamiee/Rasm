# [NO_SINGLE_USE_DECLARATION]

`taraz/no-single-use-declaration` reports a module value, function, or type read in one place, whose body belongs at its reader.

## [01]-[REASON]

A declaration with one reader makes the reader jump to another line for a value it alone needs. A private type can move into an ordinary type position when its references keep their bindings. Interfaces in heritage clauses, merged declarations, recursive types, and generic conditional types retain their declaration.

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
export const a = (size: { readonly width: number }) => size.width * 2 + 'x';
```

## [04]-[FIX]

Editors can move a plain literal into its reader. When moving a computed value, check its timing, scope, and contextual type.
