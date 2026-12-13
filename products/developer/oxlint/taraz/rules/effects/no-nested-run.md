# [NO_NESTED_RUN]

`taraz/no-nested-run` reports a runtime started inside an effect callback.

## [01]-[REASON]

`Effect.runSync`, `runPromise`, and `runFork` inside a callback of `Effect`, `Stream`, or another effect start a second runtime that loses the services, interruption, and tracing of the outer one. The callback returns the effect through `flatMap`, `suspend`, or `yield*`. Host callbacks outside an effect (`host.on`) stay free to run one.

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
