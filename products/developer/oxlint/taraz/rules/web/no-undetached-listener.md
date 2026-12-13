# [NO_UNDETACHED_LISTENER]

`taraz/no-undetached-listener` reports a listener on a global host that outlives its owner.

## [01]-[REASON]

A listener added to `process`, `window`, or `document` inside a function stays registered after the function's owner is gone, and removing a new function never matches the registered one. Registration passes `{ signal }`, or removal passes the same function.

## [02]-[REFUSED]

```ts
const start = () => {
    process.on('exit', stop);
};
emitter.off('x', () => stop());
```

## [03]-[ACCEPTED]

```ts
const start = () => {
    process.on('exit', stop);
    return () => process.off('exit', stop);
};
const watch = (signal: AbortSignal) => {
    window.addEventListener('resize', layout, { signal });
};
```
