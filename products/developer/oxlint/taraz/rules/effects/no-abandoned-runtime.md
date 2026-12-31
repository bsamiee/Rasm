# [NO_ABANDONED_RUNTIME]

`taraz/no-abandoned-runtime` reports a `ManagedRuntime` that runs an effect or reads its context in the expression that makes it.

## [01]-[REASON]

Calling a runner or reading the context on a freshly made runtime drops its disposal handle and prevents its layer's finalizers from running. Provide the layer to the effect, or keep the runtime where a host releases it. Scoped owners return `runtime.disposeEffect` from their release callback.

## [02]-[REFUSED]

```ts
import { ManagedRuntime } from 'effect';

ManagedRuntime.make(layer).runPromise(task);
```

## [03]-[ACCEPTED]

```ts
import { Effect, ManagedRuntime } from 'effect';

Effect.acquireRelease(
    Effect.sync(() => ManagedRuntime.make(layer)),
    (runtime) => runtime.disposeEffect,
);
```
