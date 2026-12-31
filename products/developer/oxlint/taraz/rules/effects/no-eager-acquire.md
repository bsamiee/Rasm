# [NO_EAGER_ACQUIRE]

`taraz/no-eager-acquire` reports construction or a native open call that runs before its scoped acquisition.

## [01]-[REASON]

Effect registers release only after acquisition succeeds. Construction outside acquisition can leave a resource open if the Effect is never run, or reuse a closed resource on the next run. Promises start their open call when evaluated, even when acquisition awaits them later. Scopes can register cleanup against an externally owned value.

`Effect.succeed(new WebSocket(url))` starts the connection immediately, including when the caller never runs the returned effect. Open the connection during acquisition and give its scope the matching release operation.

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

## [04]-[FIX]

Editors suggest `Effect.sync` around a constructor or open call written inside `Effect.succeed`.
