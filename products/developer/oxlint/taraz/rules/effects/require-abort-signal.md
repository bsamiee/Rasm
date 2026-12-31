# [REQUIRE_ABORT_SIGNAL]

`taraz/require-abort-signal` reports dropped cancellation in native `fetch` and Node Promise APIs (`events`, `fs/promises`, `stream/promises`, `timers/promises`).

## [01]-[REASON]

Interruption stops the Effect's wait for a promise. Passing the callback's `AbortSignal` lets the underlying API cancel its work when the Effect loses a race or times out. Declare an ordinary first parameter for Effect to create a signal for the callback.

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

## [04]-[FIX]

Editors suggest declaring `signal` on the callback and passing it in the options object, unless the options name a signal.
