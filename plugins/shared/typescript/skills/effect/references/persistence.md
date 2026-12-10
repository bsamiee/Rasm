# [PERSISTENCE]

## [01]-[STORES]

`KeyValueStore` holds opaque entries, and `Persistence` holds schema-typed `Exit` values with a time to live:

| [INDEX] | [BACKING]   | [KEYVALUESTORE]                                  | [PERSISTENCE]                                |
| :-----: | :---------- | :----------------------------------------------- | :------------------------------------------- |
|  [01]   | Process     | `KeyValueStore.layerMemory`                      | `Persistence.layerMemory`                    |
|  [02]   | Directory   | `KeyValueStore.layerFileSystem(directory)`       | `Persistence.layerKvs` over it               |
|  [03]   | Web Storage | `KeyValueStore.layerStorage(() => localStorage)` | `Persistence.layerKvs` over it               |
|  [04]   | SQL table   | `KeyValueStore.layerSql({ table })`              | `Persistence.layerSql`, `layerSqlMultiTable` |
|  [05]   | Redis       | None                                             | `Persistence.layerRedis`                     |

- `KeyValueStore.toSchemaStore(store, S)` encodes and decodes values, `get` returning an `Option`
- Stored shapes a schema no longer reads fail with `SchemaError`, or read as absent under `Schema.catchDecoding`
- `modify` reads and then writes without a lock, so concurrent updates of one key need one writer
- `KeyValueStore.prefix(store, prefix)` scopes keys, its `keys`, `size`, and `isEmpty` scanning the whole store
- `layerFileSystem` keeps one file per key and deletes its folder on `clear`, so each store takes its own folder
- `Persistence.layerSqlMultiTable` puts the store id in a table name unescaped, and `layerSql` takes any id
- `UserDirectories.layer` resolves `config`, `data`, `cache`, and `state` folders of an app from XDG variables, then from the platform

Buffered writes flush on an interval and once more as their scope closes:

```ts
import { type Duration, Effect, Record, Ref, Schedule } from 'effect';

const makeWriter = Effect.fn('makeWriter')(function* <A, E, R>(
    write: (rows: Record.ReadonlyRecord<string, A>) => Effect.Effect<void, E, R>,
    interval: Duration.Input,
) {
    const pending = yield* Ref.make(Record.empty<string, A>());
    const flush = Effect.gen(function* () {
        const written = yield* Ref.get(pending);
        yield* Effect.when(write(written), Effect.succeed(!Record.isEmptyRecord(written)));
        yield* Ref.update(
            pending,
            Record.filter((row, key) => written[key] !== row),
        );
    }).pipe(Effect.ignoreCause({ log: 'Warn', message: 'Flush failed' }));
    yield* Effect.addFinalizer(() => flush);
    yield* flush.pipe(Effect.repeat(Schedule.spaced(interval)), Effect.forkScoped);
    return (key: string, row: A) => Ref.update(pending, Record.set(key, row));
});
```

- Comparing by reference after a write keeps rows edited while it ran
- `Effect.addFinalizer` precedes the fork, so the last flush runs after the repeating fiber stops
- `RcMap` with `idleTimeToLive: Duration.infinity` holds one writer per key, and `RcMap.invalidate` evicts a lookup that failed

## [02]-[CACHES]

`PersistedCache` reads memory, then a `Persistence` store, then runs its lookup and stores the `Exit`. Inputs a lookup discovers are checked by a stamp stored in the entry:

```ts
import { Boolean, Duration, Effect, Exit, Schema } from 'effect';
import { Persistable, PersistedCache } from 'effect/persistence';

const Entry = Schema.Struct({ value: Schema.Json, inputs: Schema.Array(Schema.String), stamp: Schema.String });
class Computed extends Persistable.Class<{ payload: { readonly path: string } }>()('Computed', { primaryKey: ({ path }) => path, success: Entry }) {}

const makeCache = Effect.fnUntraced(function* (
    lookup: (request: Computed) => Effect.Effect<typeof Entry.Type>,
    stamp: (inputs: ReadonlyArray<string>) => Effect.Effect<string>,
) {
    const cache = yield* PersistedCache.make(lookup, {
        storeId: 'computed',
        timeToLive: Exit.match({ onFailure: () => Duration.zero, onSuccess: () => Duration.infinity }),
    });
    return Effect.fnUntraced(function* (request: Computed) {
        const entry = yield* cache.get(request);
        const current = yield* stamp(entry.inputs);
        return yield* Boolean.match(current === entry.stamp, {
            onTrue: () => Effect.succeed(entry),
            onFalse: () => Effect.andThen(cache.invalidate(request), cache.get(request)),
        });
    });
});
```

- `timeToLive` of zero keeps an `Exit` out of the store
- `primaryKey` holds every payload field, as the store compares it alone while memory compares whole requests
- `inMemoryTTL` and `inMemoryCapacity` bound the memory tier
- Stored exits that no longer decode recompute, and `cache.invalidate` clears both tiers
- `requireServicesAt: 'lookup'` moves services of the lookup from `make` to `get`

## [03]-[QUEUES]

`PersistedQueue` delivers each job at least once across processes that share a store, so a handler is idempotent:

```ts
import { Effect, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';

const Job = Schema.Struct({ order: Schema.String, total: Schema.Finite });

const makeJobs = Effect.fnUntraced(function* <E, R>(
    process: (job: typeof Job.Type, delivery: { readonly id: string; readonly attempts: number }) => Effect.Effect<void, E, R>,
) {
    const queue = yield* PersistedQueue.make({ name: 'jobs', schema: Job });
    yield* queue.take(process).pipe(Effect.ignoreCause({ log: 'Warn', message: 'Job failed' }), Effect.forever, Effect.forkScoped);
    return (job: typeof Job.Type) => queue.offer(job, { id: job.order });
});
```

- `take` completes a job on success, retries it by `retrySchedule` on failure, and returns it without spending an attempt on interruption
- Attempts count from 1 as a job is claimed, so a crash spends one, and `maxAttempts` ends in a dead letter
- `Schedule.upTo({ duration })` in `retrySchedule` caps the sum of delays, as the schedule replays by attempt count
- Jobs that fail to decode become dead letters without reaching `take`
- `offer(value, { id })` drops a duplicate until cleanup removes the finished job, or under `deduplicate: 'untilExecuted'` until it is done
- `delay` postpones the first delivery on the store's clock, and an infinite delay stores nothing
- `PersistedQueue.layer` runs over `layerStoreMemory`, `layerStoreRedis()`, or `layerStoreSql()`
- Deploys run `layerMigrationsSql()` and workers `layerStorageSql()`, which needs row privileges alone
- `layerStoreSql()` migrates at startup under an exclusive lock on PostgreSQL
- One instance runs `layerCleanup()`, pruning finished jobs after `timeToLive` and dead letters after `failedTimeToLive`

## [04]-[LIMITS]

`RateLimiter` and `CircuitBreaker` guard an operation by string key, over process memory or Redis (`layerStoreMemory`, `layerStoreRedis()`):
- `limiter.consume({ key, limit, window, algorithm, tokens })` spends a `'fixed-window'` or `'token-bucket'` budget
- `onExceeded: 'fail'` fails with `RateLimitExceeded` and its `retryAfter`, `'delay'` returns the wait in `ConsumeResult.delay`
- `RateLimiter.makeWithRateLimiter` delays a wrapped effect by that wait, `RateLimiter.sleep(limiter, options)` sleeps it out
- `CircuitBreaker.layer({ tripPolicy, openDuration })` trips on `consecutive(n)` failures or `rate({ threshold, size, minimumCalls })`
- `openDuration` takes a `Schedule` that advances with each consecutive opening, its exponential form capped by the schedule itself
- `breaker.execute({ key, classify })` fails with `CircuitOpen` while open, then lets one probe through and fails others with `CircuitHalfOpen`
- `classify(exit, { probe })` returns `CircuitBreaker.success`, `ignored`, or `failure({ retryAfter })`, extending one opening up to a cap
- `Effect.timeout` and `Effect.retry` go inside `execute` to record one outcome per call, retries of a rejection outside
- Breakers that share a key and store share a circuit, and distinct keys or a Redis `prefix` separate them
