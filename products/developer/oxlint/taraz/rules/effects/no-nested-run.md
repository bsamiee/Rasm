# [NO_NESTED_RUN]

`taraz/no-nested-run` reports a runtime started inside an effect callback.

## [01]-[REASON]

`Effect.runSync`, `runPromise`, and `runFork` start a separate runtime when an Effect combinator invokes the callback. Return the effect through `flatMap`, `suspend`, or `yield*` so it runs with the outer services, interruption, and tracing. A function stored as an Effect's success value is invoked by its eventual caller.

Keep the disposal handle when a host needs a `ManagedRuntime`. Calling a runner or reading the context on a freshly created runtime loses that handle. A scoped owner can return `runtime.disposeEffect` directly from its release callback.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.map(a, () => Effect.runSync(b));
Effect.tryPromise({ try: () => Effect.runPromise(b), catch: toError });
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.flatMap(a, () => b);
host.on('x', () => Effect.runFork(run));
```
