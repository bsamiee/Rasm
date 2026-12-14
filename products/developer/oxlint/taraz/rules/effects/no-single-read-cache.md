# [NO_SINGLE_READ_CACHE]

`taraz/no-single-read-cache` reports a newly allocated cache whose only reader immediately runs one lookup in the same scope.

## [01]-[REASON]

Cache lookup runs on first read. With one read, cache allocation and bookkeeping add overhead to that lookup. Acquire a cache in the shared scope of calls that reuse its results.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

const once = Effect.gen(function* () {
    const load = yield* Effect.cached(read);
    return yield* load;
});
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

const cached = Effect.gen(function* () {
    const load = yield* Effect.cached(read);
    return { load, digest: Effect.map(load, hash) };
});
```

## [04]-[FIX]

`oxlint --fix` removes `Effect.cached` where `Effect.flatten` reads it at once.
