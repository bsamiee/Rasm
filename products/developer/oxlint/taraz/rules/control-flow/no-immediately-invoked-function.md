# [NO_IMMEDIATELY_INVOKED_FUNCTION]

`taraz/no-immediately-invoked-function` reports a function called where it is written.

## [01]-[REASON]

An immediately invoked function wraps steps in a scope only to run them once, which hides their order from the enclosing body. Its steps bind in the enclosing body. Async and generator functions establish a distinct execution boundary. A function may also own resource disposal, its receiver, or its arguments.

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
