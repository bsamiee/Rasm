# [NO_PACKED_BINDING]

`taraz/no-packed-binding` reports an array or object literal built only to unpack its fields at once.

## [01]-[REASON]

Bind independent values directly. Make evaluations whose results are discarded explicit. A type annotation or `satisfies` can give the literal a contract of its own.

## [02]-[REFUSED]

```ts
const [a, b] = [1, two()] as const;
const { name } = { name: reader.text(), reserved: reader.text() };
```

## [03]-[ACCEPTED]

```ts
const a = 1;
const b = two();
const name = reader.text();
reader.text();
```

Literal values finish evaluating before any destructured binding is initialized. Preserve that order, including reads through callbacks.

## [04]-[FIX]

Editors suggest one `const` statement per value, in evaluation order.
