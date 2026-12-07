# [PERSISTENCE]

## [01]-[STORES]

State outliving one call selects `KeyValueStore` for opaque entries or `Persistence` for schema-typed `Exit` results with time-to-live:

| [INDEX] | [BACKING]   | [KEYVALUESTORE]                                  | [PERSISTENCE]                                |
| :-----: | :---------- | :----------------------------------------------- | :------------------------------------------- |
|  [01]   | Process     | `KeyValueStore.layerMemory`                      | `Persistence.layerMemory`                    |
|  [02]   | Directory   | `KeyValueStore.layerFileSystem(directory)`       | `Persistence.layerKvs` over it               |
|  [03]   | Web Storage | `KeyValueStore.layerStorage(() => localStorage)` | `Persistence.layerKvs` over it               |
|  [04]   | SQL table   | `KeyValueStore.layerSql({ table })`              | `Persistence.layerSql`, `layerSqlMultiTable` |
|  [05]   | Redis       | None                                             | `Persistence.layerRedis`                     |

Store rules:
- `KeyValueStore.toSchemaStore(store, S)` encodes and decodes typed values via JSON codecs, returning `Option` from `get`
- Schema stores fail with `SchemaError` on incompatible stored shapes unless the schema catches decoding failures as absent
- `modify` reads then writes without locking, losing concurrent updates on one key
- `KeyValueStore.prefix(store, prefix)` scopes keys while `keys`, `size`, and `isEmpty` scan and filter every key underneath
- `layerFileSystem` writes one percent-encoded file per key and removes its whole directory on `clear`, isolating one store per directory
- `Persistence.layerSqlMultiTable` interpolates `effect_persistence_<storeId>` unescaped; arbitrary store identifiers use `layerSql`
- `UserDirectories.layer` resolves `config`, `data`, `cache`, and `state` folders per app name, reading XDG variables first
- On macOS, `UserDirectories` resolves kinds outside `cache` to `~/Library/Application Support/<app>`

Write-behind batching buffers fast document edits in a `Ref` and flushes on an interval and scope finalizer:

```ts
const makeWriter = Effect.fn('makeWriter')(function* (write: (rows: Record.ReadonlyRecord<string, Item>) => Effect.Effect<void, SqlError>, interval: Duration.Input) {
    const pending = yield* Ref.make(Record.empty<string, Item>());
    const flush = Effect.gen(function* () {
        const written = yield* Ref.get(pending);
        yield* Effect.when(write(written), Effect.succeed(!Record.isEmptyRecord(written)));
        yield* Ref.update(pending, Record.filter((item, key) => written[key] !== item));
    }).pipe(Effect.catch((error) => Effect.logWarning('Flush failed', error)));
    yield* Effect.addFinalizer(() => flush);
    yield* flush.pipe(Effect.repeat(Schedule.spaced(interval)), Effect.forkScoped);
    return (key: string, item: Item) => Ref.update(pending, Record.set(key, item));
});
```

`Item` is the buffered record and `write` upserts rows in one transaction:
- Filtering by object identity removes flushed entries while retaining edits written during `write`
- Registering a finalizer before forking runs a final flush after the repeat fiber stops
- Pair with `RcMap` (`idleTimeToLive: Duration.infinity`) to open one writer per key and flush on release
- Call `RcMap.invalidate` on lookup error to evict failed lookups from kept entries

## [02]-[CACHES]

`PersistedCache` checks its in-memory `Cache`, then a `Persistence` store, then executes the lookup and stores its `Exit`. Caches compare keys alone and validate discovered inputs by hashing a stamp stored in the entry:

```ts
class Computed extends Persistable.Class<{ payload: { readonly digest: string; readonly path: string } }>()('Computed', { primaryKey: ({ digest, path }) => `${digest}:${path}`, success: Summary }) {}

const makeCache = Effect.fnUntraced(function* (compute: (path: string) => Effect.Effect<Omit<Summary, 'stamp'>>, stamp: (inputs: readonly string[]) => Effect.Effect<string>) {
    const lookup = Effect.fnUntraced(function* (request: Computed) {
        const computed = yield* compute(request.path);
        return new Summary({ ...computed, stamp: yield* stamp(computed.inputs) });
    });
    const cache = yield* PersistedCache.make(lookup, { storeId: 'computed', timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
    return Effect.fnUntraced(function* (request: Computed) {
        const cached = yield* cache.get(request);
        return (yield* stamp(cached.inputs)) === cached.stamp ? cached : yield* Effect.andThen(cache.invalidate(request), cache.get(request));
    });
});
```

`Summary` holds computed output, discovered `inputs`, and their `stamp`; `digest` hashes inputs known before lookup:
- `timeToLive(exit, request)` returning zero or less skips persistence, preventing failed lookups from reaching storage
- `inMemoryTTL` (10 seconds for successes and failures) and `inMemoryCapacity` (1024) bound the memory tier
- Memory hits compare every request field while store hits compare `primaryKey` alone; include every payload field in `primaryKey`
- Stored exits failing schema decode act as cache misses and recompute; `cache.invalidate(request)` clears both tiers
- `PersistedCache.make` requires `Persistence` and `Scope`; `requireServicesAt: 'lookup'` defers lookup service requirements to `get`

## [03]-[QUEUES]

`PersistedQueue` coordinates at-least-once jobs across fibers and processes sharing a store. Consumers fork a `take` loop and expose `offer`:

```ts
const makeQueue = Effect.fnUntraced(function* <E, R>(name: string, process: (delivery: Delivery, attempts: number) => Effect.Effect<unknown, E, R>) {
    const queue = yield* PersistedQueue.make({ name, schema: OrderEvent });
    yield* queue.take((event, { id, attempts }) => process({ id, event }, attempts)).pipe(Effect.ignoreCause({ log: 'Warn', message: `Queue ${name} failed` }), Effect.forever, Effect.forkScoped);
    return ({ id, event }: Delivery) => queue.offer(event, { id });
});
```

`OrderEvent` is the job schema and `Delivery` pairs `id` with decoded `event`:
- `take` marks elements complete on success, releases them without consuming an attempt on interruption, and schedules retries on failure
- Attempts increment when claimed (1-based), consuming an attempt on process crash; handlers must be idempotent
- `maxAttempts` defaults to 10; `retrySchedule` defaults to exponential backoff from 1 second capped at 5 minutes, replayed by attempt count
- Replay simulates elapsed time from summed delays; `Schedule.upTo({ duration })` caps summed delays in place of wall clock time
- Elements failing schema decode mark failed immediately and never reach `take`
- `offer(value, { id })` deduplicates by `id` until `layerCleanup` removes completed entries (`deduplicate: 'untilRemoved'` default)
- `deduplicate: 'untilExecuted'` frees `id` once done or dead-lettered, ignoring active duplicates; handlers read current state
- `delay` postpones initial delivery using the store clock (SQL rounds up to whole seconds); infinite delays store nothing and skip deduplication
- `PersistedQueue.layer` runs over `layerStoreMemory`, `layerStoreRedis()`, or SQL stores
- Split SQL DDL and DML privileges with `layerMigrationsSql()` (or `migrationsSql()` in a migrator) at deploy and `layerStorageSql()` on workers
- `layerStorageSql()` requires only `SELECT`, `INSERT`, `UPDATE`, `DELETE`, and PostgreSQL sequence `USAGE`
- `layerStoreSql()` combines migrations and storage, taking a PostgreSQL `ACCESS EXCLUSIVE` lock on `<tableName>_migrations` at startup
- Run `layerCleanup()` in one instance to prune completed entries after `timeToLive` (30 days default) and dead letters after `failedTimeToLive`

## [04]-[LIMITS]

`RateLimiter` and `CircuitBreaker` guard operations by string key over memory (`RateLimiter.layerStoreMemory`, `CircuitBreaker.layerStoreMemory()`) or shared Redis (`layerStoreRedis()`):
- `limiter.consume({ key, limit, window, algorithm, onExceeded, tokens })` enforces `'fixed-window'` (default) or `'token-bucket'` budgets
- `onExceeded: 'fail'` (default) fails with `RateLimitExceeded` holding `retryAfter`; `'delay'` returns the wait in `ConsumeResult.delay`
- `RateLimiter.makeWithRateLimiter` delays wrapped effects by `ConsumeResult.delay`; `RateLimiter.sleep(limiter, options)` sleeps out the wait
- `CircuitBreaker.layer({ tripPolicy, openDuration })` trips on `consecutive(n)` failures or `rate({ threshold, size, minimumCalls })`
- `openDuration` accepts a duration or a `Schedule` advancing per consecutive opening; cap exponential schedules explicitly
- `CircuitBreaker.failure({ retryAfter })` extends one opening up to `maxOpenDuration` (1 hour default), which never caps `openDuration`
- `breaker.execute({ key, classify })` rejects open calls with `CircuitOpen` and admits one half-open probe, rejecting peers with `CircuitHalfOpen`
- `classify(exit, { probe })` maps outcomes to `CircuitBreaker.success`, `ignored`, or `failure({ retryAfter })`; interruptions classify as `ignored`
- Place `Effect.retry` and `Effect.timeout` inside `execute` to record one call outcome per attempt; place rejection retries outside
- Breakers sharing one key and store share one circuit regardless of policy; isolate policies by distinct keys or Redis `prefix`
