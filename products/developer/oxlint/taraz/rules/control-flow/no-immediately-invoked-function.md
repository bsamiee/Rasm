# [NO_IMMEDIATELY_INVOKED_FUNCTION]

`taraz/no-immediately-invoked-function` reports a function called where it is written.

## [01]-[REASON]

Inline an immediately invoked function whose body returns one expression and needs no arguments or parameters. Bind its steps in the enclosing body when the call occupies an entire statement, return value, or single initializer. Branches or arguments may need to keep their evaluation order and scope. Async execution, generators, resource disposal, early returns, and reads of a function’s receiver or arguments can also require the boundary.

## [02]-[REFUSED]

```ts
const a = (() => {
    const b = read();
    return b + 1;
})();
```

## [03]-[ACCEPTED]

```ts
const b = read();
const a = b + 1;
```

## [04]-[FIX]

`oxlint --fix` writes the returned expression in place of a call without parameters. Functions with statements stay for a manual move.
