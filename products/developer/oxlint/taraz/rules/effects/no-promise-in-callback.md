# [NO_PROMISE_IN_CALLBACK]

`taraz/no-promise-in-callback` reports a promise settled by hand into an effect callback.

## [01]-[REASON]

`Effect.callback` with `promise.then(resume)` drops rejections and interruption, as the callback never learns the promise failed. `Effect.tryPromise` turns a promise into an effect with its failure, and `Stream.fromAsyncIterable` or `Queue.into` feed repeated values.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.callback((resume) => {
    run().then((n) => resume(Effect.succeed(n)));
});
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.tryPromise({ try: () => run(), catch: toError });
Effect.callback((resume) => {
    host.once('x', () => resume(Effect.void));
});
```
