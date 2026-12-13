# [REQUIRE_ABORT_SIGNAL]

`taraz/require-abort-signal` reports dropped cancellation in native fetch, Node file reads, and Node Promise timers.

## [01]-[REASON]

Interrupting an Effect stops its wait for a Promise. Passing its callback’s `AbortSignal` lets the underlying API cancel the work. Effect creates a signal only when the callback declares a first parameter without a default.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.tryPromise(() => fetch('https://example.test')).pipe(Effect.timeout('2 seconds'));
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.tryPromise((signal) => fetch('https://example.test', { signal })).pipe(Effect.timeout('2 seconds'));
```
