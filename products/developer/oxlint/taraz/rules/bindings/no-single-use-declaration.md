# [NO_SINGLE_USE_DECLARATION]

`taraz/no-single-use-declaration` reports a module value, function, or type read in one place, whose body belongs at its reader.

## [01]-[REASON]

A declaration with one reader makes the reader jump to another line for a value it alone needs. Declarations stay when they carry more than placement: numbers, exports, recursive types, generic interfaces, interfaces using `this`, values with a type annotation or `satisfies`, test tables read by `each` or `for`, and arrays, objects, sets, and schemas read inside a function or loop, which would otherwise rebuild on each call.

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
