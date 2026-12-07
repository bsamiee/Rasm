# [CONCURRENCY]

## [01]-[FIBERS_AND_SUPERVISION]

Keep short-lived parallelism inside `Effect.all`, `Effect.forEach`, `Effect.raceAll`, or `Stream`; fork only when work outlives its starting step, matching lifetime to its owner:

| [INDEX] | [FORK]                            | [LIFETIME]                                           |
| :-----: | :-------------------------------- | :--------------------------------------------------- |
|  [01]   | `Effect.forkChild`                | Ends automatically with parent fiber                 |
|  [02]   | `Effect.forkScoped`               | Ends when enclosing `Scope` closes                   |
|  [03]   | `Effect.forkIn(scope)`            | Ends when specified external `Scope` closes          |
|  [04]   | `FiberSet.run(set, effect)`       | Dynamic job collection ending with set scope         |
|  [05]   | `FiberMap.run(map, key, effect)`  | One fiber per key; new run interrupts existing fiber |
|  [06]   | `FiberHandle.run(handle, effect)` | Single slot; new run interrupts running fiber        |
|  [07]   | `Effect.forkDetach`               | Independent fiber running until completion or cancel |

```ts
import { Effect, Fiber, FiberSet } from 'effect';

const raceDetached = Effect.fnUntraced(function* <A, E>(
    active: FiberSet.FiberSet<A, E>,
    work: Effect.Effect<A, E>,
    early: Effect.Effect<A>,
) {
    const fiber = yield* FiberSet.run(active, work);
    return yield* Fiber.join(fiber).pipe(
        Effect.raceFirst(early),
        Effect.interruptible,
        Effect.onInterrupt(() => Fiber.interrupt(fiber)),
    );
}, Effect.uninterruptible);
```

- Treat fibers directly as outcomes (`Fiber.join`, `Fiber.await`, `fiber.pollUnsafe()`) instead of allocating redundant `Deferred` cells
- Pass `{ onlyIfMissing: true }` to `FiberMap.run` or `FiberHandle.run` when duplicate triggers keep the running fiber instead of interrupting it
- `startImmediately` defaults: `FiberSet`/`FiberMap`/`FiberHandle.run` default `true`, while `forkChild`/`forkScoped`/`forkDetach` default `false`
- Log unjoined background failures with `Effect.tapCause(Effect.logError)`, preventing silent defect loss
- Bridge host callbacks into scoped fiber sets through `FiberSet.makeRuntime<R>()` and `FiberSet.makeRuntimePromise<R>()`
- Attach supervisors via `Effect.withSupervisor` or `Supervisor.layer` (additive), or replace/opt out via `Layer.succeed(Supervisor.Supervisor, …)`
- Keep `Supervisor` hooks synchronous, non-mutating, and weak-referenced; use `typescript:debugging` for `FiberDiagnostics` inspection

## [02]-[STREAMS]

Model pull-based sequences, backpressured event sources, and paginated traversals with `Stream<A, E, R>`:

| [INDEX] | [SOURCE]                   | [CONSTRUCTOR]                                                        |
| :-----: | :------------------------- | :------------------------------------------------------------------- |
|  [01]   | `EventTarget` events       | `Stream.fromEventListener(target, type)`                             |
|  [02]   | Custom subscribe/remove    | `Stream.callback` acquiring and releasing inside `Scope`             |
|  [03]   | Iterables, async iterables | `Stream.fromIterable`, `Stream.fromAsyncIterable(iterable, onError)` |
|  [04]   | Scheduled polling          | `Stream.fromEffectSchedule(read, schedule)`                          |
|  [05]   | Cursor or state pagination | `Stream.paginate(seed, step)`                                        |
|  [06]   | Reactive state updates     | `SubscriptionRef.changes`, `TxSubscriptionRef.changesStream`         |

- Bound `Stream.callback` with `{ bufferSize, strategy }` (`'suspend'`, `'dropping'`, `'sliding'`); `Queue.make`/`share` use `{ capacity, strategy }`
- Close or fail a `Stream.callback` when an effectful producer ends by wrapping it in `Queue.into(queue)`
- Fan out one upstream subscription via `Stream.share(stream, { capacity, replay, idleTimeToLive })`; `replay: 1` serves `Stream.runHead`
- Seed state from the head without restarting upstream via `Stream.peel(stream, Sink.head())`; use `Stream.switchMap` to cancel prior streams
- Emit stateful steps via `Stream.mapAccum` or `mapAccumEffect`, debounce via `Stream.debounce`, and combine latest values via `Stream.zipLatestAll`
- Filter via `Stream.filter` before `Stream.mapEffect(f, { concurrency, unordered })`; export via `Stream.toAsyncIterable` or `toReadableStream`
- Acquire stream resources via `flow(Effect.fn(body), Stream.unwrap)`, running scope finalizers on stream halt

## [03]-[TRANSACTIONAL_MEMORY]

Coordinate multi-object atomic updates through software transactional memory (`Effect.tx`) instead of manual lock ordering or ad-hoc semaphores:

```ts
import { Effect, Option, TxHashMap, TxRef } from 'effect';

const transfer = Effect.fn('Ledger.transfer')(function* (
    balances: TxHashMap.TxHashMap<string, number>,
    auditCount: TxRef.TxRef<number>,
    from: string,
    to: string,
    amount: number,
) {
    return yield* Effect.tx(
        Effect.gen(function* () {
            const available = yield* Effect.filterOrElse(
                Effect.map(TxHashMap.get(balances, from), Option.getOrElse(() => 0)),
                (balance) => balance >= amount,
                () => Effect.txRetry,
            );
            const currentTarget = Option.getOrElse(yield* TxHashMap.get(balances, to), () => 0);
            yield* TxHashMap.set(balances, from, available - amount);
            yield* TxHashMap.set(balances, to, currentTarget + amount);
            yield* TxRef.update(auditCount, (n) => n + 1);
            return available - amount;
        }),
    );
});
```

Select the transactional structure matching shared state shape:
- Scalars and change streams: `TxRef` (atomic cell), `TxSubscriptionRef` (atomic cell with `changesStream`), `TxDeferred` (one-shot completion)
- Collections: `TxHashMap`, `TxHashSet`, `TxChunk`
- Queues and broadcast: `TxQueue`, `TxPriorityQueue`, `TxPubSub`
- Locking primitives: `TxSemaphore`, `TxReentrantLock`
- Single `Tx*` operations auto-commit (`R = never`); `Effect.tx` batches structures atomically and discharges `Transaction` for `Effect.txRetry`
- Call `Effect.txRetry` inside `Effect.tx` to suspend automatically until any read transactional variable changes, eliminating polling loops
- Keep `Effect.tx` bodies purely transactional without external IO, as conflicting commits retry automatically

## [04]-[COORDINATION_CACHES_AND_POOLS]

Select the coordination, caching, or batching handle matching resource ownership and concurrency bounds:

| [INDEX] | [PRIMITIVE]                         | [PURPOSE]                                                                  |
| :-----: | :---------------------------------- | :------------------------------------------------------------------------- |
|  [01]   | `SubscriptionRef`                   | Mutable value with `changes` stream and `modifyEffect`                     |
|  [02]   | `SynchronizedRef`                   | Serialized effectful read-modify-write via `updateEffect`/`modifyEffect`   |
|  [03]   | `Latch`                             | Gate blocking fibers via `whenOpen` until `open` or `release`              |
|  [04]   | `Semaphore`, `PartitionedSemaphore` | Global permits (`withPermitsTraced`, `takeScoped`) or fair per-key permits |
|  [05]   | `PubSub`                            | Multi-subscriber broadcast with bounded capacity and replay                |
|  [06]   | `Cache`, `ScopedCache`              | Keyed memoization with TTL, capacity, and scoped cleanup                   |
|  [07]   | `RcRef`, `RcMap`                    | Reference-counted single or keyed resource with `idleTimeToLive`           |
|  [08]   | `Pool`                              | Reusable resource pool lent to `concurrency` callers per item              |
|  [09]   | `RequestResolver`                   | Concurrent lookup batching (`batchN`, `setDelay`, `makeGrouped`)           |

- Deduplicate one value via `Effect.cachedWithTTL(effect, (exit) => ttl)` or keyed lookups via `Cache.makeWith(lookup, options)`
- Cache scoped values via `ScopedCache.makeWith({ lookup, capacity, timeToLive, requireServicesAt })` (options object; expired entries close lazily)
- Compute `timeToLive` in `Cache.makeWith` from each lookup's `Exit` (zero on transient failure), reading hits via `Cache.getSuccess`
- Pass `PartitionedSemaphore` `withPermit`, `withPermits`, `withPermitsIfAvailable`, `take`, or `release` for fair per-key permit bounds
- Release idle keyed sessions via `RcMap.make({ lookup, idleTimeToLive })`, evicting broken entries with `RcMap.invalidate` or `Pool.invalidate`
- Batch independent concurrent lookups against external APIs through `RequestResolver.make`, completing every entry with `Request.complete`

## [05]-[SCHEDULES_CRON_AND_EXECUTION_PLANS]

Model retries, polling, calendar recurrence, and tiered fallback providers as pure values:

```ts
import { Context, Duration, Effect, ExecutionPlan, Layer, Schedule } from 'effect';

class Backend extends Context.Service<Backend, { readonly fetch: Effect.Effect<string, Error> }>()('@app/Backend') {}

const backoff = Schedule.min([Schedule.exponential('200 millis'), Schedule.spaced('10 seconds')]).pipe(
    Schedule.jittered,
);

const nightly = Schedule.cron('0 2 * * *', 'UTC');

const failover = ExecutionPlan.make(
    { provide: Layer.succeed(Backend, { fetch: Effect.succeed('primary') }), attempts: 2, schedule: backoff },
    { provide: Layer.succeed(Backend, { fetch: Effect.succeed('fallback') }) },
);

const fetchResilient = Backend.use((backend) => backend.fetch).pipe(Effect.withExecutionPlan(failover));

const pollUntilReady = (check: Effect.Effect<Duration.Duration>) =>
    Effect.repeat(check, {
        while: Duration.isFinite,
        schedule: Schedule.forever.pipe(Schedule.addDelay(({ input }) => Effect.succeed(input))),
    });
```

- Retry transient failures selectively with `Effect.retry({ schedule: backoff, while: isTransient })`, failing immediately on permanent reasons
- Poll until convergence via `Effect.repeat(probe, { until, schedule })`, reading attempt counts and elapsed time from `Schedule.CurrentMetadata`
- Pass cron strings directly to `Schedule.cron('0 2 * * *', 'UTC')`; use `Cron.parse`, `match`, `next`, `prev`, and `sequence` for calendar queries
- Compose provider fallbacks via `ExecutionPlan.make({ provide, attempts, while, schedule })`, `ExecutionPlan.merge`, and `plan.captureRequirements`
- Apply plans via `Effect.withExecutionPlan` or `Stream.withExecutionPlan`, reading `AttemptStart`/`AttemptSuccess`/`AttemptFailure` via `onEvent`
