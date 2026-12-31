# [NO_UNDETACHED_LISTENER]

`taraz/no-undetached-listener` reports listeners on global hosts with no matching cleanup.

## [01]-[REASON]

DOM removal matches the target, event type, listener identity, and capture flag. Pass an abort signal tied to the registration's lifetime or remove the matching listener on cleanup. Another inline callback cannot remove the registered listener. One-shot listeners remove themselves after their event fires. [DOM EventTarget](https://dom.spec.whatwg.org/#interface-eventtarget)

Node's `process.on` and `process.addListener` take an event and listener. Use `process.once` for a one-shot listener or pass both values to `process.off` on cleanup. [Node EventEmitter](https://nodejs.org/api/events.html#class-eventemitter)

## [02]-[REFUSED]

```ts
const start = () => {
    window.addEventListener('focus', refresh, true);
    return () => window.removeEventListener('focus', refresh);
};
```

## [03]-[ACCEPTED]

```ts
const start = () => {
    window.addEventListener('focus', refresh, true);
    return () => window.removeEventListener('focus', refresh, true);
};

const watch = (signal: AbortSignal) => window.addEventListener('resize', layout, { signal });

const wait = () => {
    process.on('exit', stop);
    return () => process.off('exit', stop);
};
```
