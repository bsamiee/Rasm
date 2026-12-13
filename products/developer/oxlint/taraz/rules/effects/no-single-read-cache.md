# [NO_SINGLE_READ_CACHE]

`taraz/no-single-read-cache` reports a newly allocated cache whose only reader immediately runs one lookup in the same scope.

## [01]-[REASON]

The first cache read runs the lookup. A single read adds cache allocation and bookkeeping to that lookup. Where several calls need the result, acquire the cache in their shared scope.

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
