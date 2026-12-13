# [NO_EAGER_ACQUIRE]

`taraz/no-eager-acquire` reports construction or a native open call that runs before its scoped acquisition.

## [01]-[REASON]

Effect registers release only after acquisition succeeds. Construction outside the acquire can leave a resource open if the Effect is never run, or reuse a closed resource on the next run. A promise starts its open call when that call runs, even when the acquisition awaits it later. A scope can register cleanup against an externally owned value.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.acquireRelease(Effect.succeed(new Worker(url)), terminate);
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.acquireRelease(Effect.sync(() => new Worker(url)), terminate);
```
