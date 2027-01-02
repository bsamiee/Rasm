# [CONCURRENCY]

## [01]-[FIBERS_AND_SUPERVISION]

Work ending inside its step runs in `Effect.all`, `Effect.forEach`, or `Stream`, and work outliving it forks under the owner of its lifetime:

| [INDEX] | [FORK]                            | [LIFETIME]                                                   |
| :-----: | :-------------------------------- | :----------------------------------------------------------- |
|  [01]   | `Effect.forkChild`                | Parent fiber                                                 |
|  [02]   | `Effect.forkScoped`, `forkIn`     | Enclosing `Scope`, or the one given                          |
|  [03]   | `FiberSet.run(set, effect)`       | Scope of the set                                             |
|  [04]   | `FiberMap.run(map, key, effect)`  | Scope of the map, a new run interrupting the one under `key` |
|  [05]   | `FiberHandle.run(handle, effect)` | Scope of the handle, a new run interrupting the last         |
|  [06]   | `Effect.forkDetach`               | Until completion or interruption                             |

Waiting and working separate once the fiber belongs to a set, so `early` ends the wait and leaves the job running:

```ts
import { Effect, Fiber, FiberSet } from 'effect';

const joinOr = Effect.fnUntraced(function* <A, E>(jobs: FiberSet.FiberSet<A, E>, work: Effect.Effect<A, E>, early: Effect.Effect<A>) {
    const fiber = yield* FiberSet.run(jobs, work);
    return yield* Fiber.join(fiber).pipe(
        Effect.raceFirst(early),
        Effect.interruptible,
        Effect.onInterrupt(() => Fiber.interrupt(fiber)),
    );
}, Effect.uninterruptible);
```

- Fibers hold their own outcome (`Fiber.join`, `Fiber.await`, `fiber.pollUnsafe()`), so a `Deferred` serves outcomes no fiber produces
- `{ onlyIfMissing: true }` on `FiberMap.run` and `FiberHandle.run` keeps the running fiber on a duplicate trigger
- `run` of a fiber collection starts its effect before returning, `fork*` at the next yield unless `{ startImmediately: true }`
- Unjoined fibers end with `Effect.tapCause(Effect.logError)`, as no caller reads their failure
- `FiberSet.makeRuntime<R>()` and `makeRuntimePromise<R>()` run host callbacks inside a set
- `Effect.withSupervisor` and `Supervisor.layer` add a supervisor with synchronous hooks, holding fibers by weak reference

## [02]-[STREAMS]

`Stream<A, E, R>` pulls from each source with backpressure:

| [INDEX] | [SOURCE]                   | [CONSTRUCTOR]                                                        |
| :-----: | :------------------------- | :------------------------------------------------------------------- |
|  [01]   | `EventTarget` events       | `Stream.fromEventListener(target, type)`                             |
|  [02]   | Subscribe and unsubscribe  | `Stream.callback`, acquiring and releasing inside its `Scope`        |
|  [03]   | Iterables, async iterables | `Stream.fromIterable`, `Stream.fromAsyncIterable(iterable, onError)` |
|  [04]   | Scheduled reads            | `Stream.fromEffectSchedule(read, schedule)`                          |
|  [05]   | Cursor pagination          | `Stream.paginate(seed, step)`                                        |
|  [06]   | State updates              | `SubscriptionRef.changes`, `TxSubscriptionRef.changesStream`         |

- `{ bufferSize, strategy }` bounds `Stream.callback`, `{ capacity, strategy }` `Queue.make` and `Stream.share`
- `Queue.into(queue)` closes or fails a `Stream.callback` with the effect producing into it
- `Stream.share` serves many consumers from one upstream, `replay: 1` handing late ones the last value
- `Stream.peel(stream, Sink.head())` splits off the first element and continues the same pull
- `Stream.switchMap` interrupts the previous inner stream, `Stream.debounce` waits for a pause, `Stream.zipLatestAll` joins latest values
- `Stream.filter` runs ahead of `Stream.mapEffect(f, { concurrency, unordered })`, so dropped elements start no effect
- `flow(Effect.fn(body), Stream.unwrap)` acquires resources for a stream and releases them as it halts
- `Stream.toAsyncIterable` and `Stream.toReadableStream` hand a stream to the host

## [03]-[TRANSACTIONAL_MEMORY]

`Effect.tx` commits reads and writes across structures as one, and `Effect.txRetry` suspends until a value it read changes:

```ts
import { Effect, Number, Option, TxHashMap, flow } from 'effect';

const transfer = Effect.fn('Ledger.transfer')(function* (
    balances: TxHashMap.TxHashMap<string, number>,
    { from, to, amount }: { readonly from: string; readonly to: string; readonly amount: number },
) {
    yield* Effect.filterOrElse(TxHashMap.get(balances, from), Option.exists(Number.isGreaterThanOrEqualTo(amount)), () => Effect.txRetry);
    yield* TxHashMap.modify(balances, from, Number.subtract(amount));
    yield* TxHashMap.modifyAt(
        balances,
        to,
        flow(
            Option.getOrElse(() => 0),
            Number.sum(amount),
            Option.some,
        ),
    );
}, Effect.tx);
```

- Single `Tx*` operations commit by themselves outside `Effect.tx`
- Conflicting commits rerun the body, so IO stays outside it
- Values and completion: `TxRef`, `TxSubscriptionRef`, `TxDeferred`
- Collections: `TxHashMap`, `TxHashSet`, `TxChunk`
- Queues and broadcast: `TxQueue`, `TxPriorityQueue`, `TxPubSub`
- Locks: `TxSemaphore`, `TxReentrantLock`

## [04]-[COORDINATION_CACHES_AND_POOLS]

Each primitive answers one question about who holds a value or a permit, and for how long:

| [INDEX] | [PRIMITIVE]            | [PURPOSE]                                                              |
| :-----: | :--------------------- | :--------------------------------------------------------------------- |
|  [01]   | `SynchronizedRef`      | Effectful read-modify-write, one at a time                             |
|  [02]   | `SubscriptionRef`      | `SynchronizedRef` with a `changes` stream                              |
|  [03]   | `Latch`                | Gate fibers pass by `whenOpen`                                         |
|  [04]   | `Semaphore`            | Global permits, `takeScoped` for a scope                               |
|  [05]   | `PartitionedSemaphore` | Permits shared fairly across keys                                      |
|  [06]   | `PubSub`               | Broadcast with capacity and replay                                     |
|  [07]   | `Cache`                | Lookup per key with capacity and time to live                          |
|  [08]   | `ScopedCache`          | `Cache` of scoped values, an expired one closed at the next key access |
|  [09]   | `RcRef`, `RcMap`       | Resource shared by count, kept for `idleTimeToLive` after the last use |
|  [10]   | `Pool`                 | Instances of one resource lent out one by one                          |
|  [11]   | `RequestResolver`      | Concurrent lookups answered as one batch                               |

- `Effect.cachedWithTTL(effect, (exit) => ttl)` caches one value, and `Cache.makeWith` takes `timeToLive` from each key's `Exit`, zero for a failure
- `RcMap.invalidate` and `Pool.invalidate` evict a broken entry
- Shared mutable host handles (canvas, GPU, IO) serialize access through `Semaphore.make(1)` (`withPermit`) or exclusive `Pool` checkouts
- `RequestResolver.make` completes each entry by `Request.complete`, `batchN` capping a batch and `setDelay` widening its window

## [05]-[SCHEDULES_CRON_AND_EXECUTION_PLANS]

Retry, recurrence, and fallback are values an effect takes at its call:

```ts
import { Context, Effect, ExecutionPlan, Layer, Schedule, Schema } from 'effect';

class ModelError extends Schema.TaggedError<ModelError>()('ModelError', {
    reason: Schema.TaggedUnion({ Throttled: { after: Schema.Duration }, Refused: {} }),
}) {}
class Model extends Context.Service<Model, { readonly complete: (prompt: string) => Effect.Effect<string, ModelError> }>()('@app/Model') {}

const backoff = Schedule.min([Schedule.exponential('200 millis'), Schedule.spaced('10 seconds')]).pipe(
    Schedule.jittered,
    Schedule.upTo({ times: 4 }),
);
const complete = (prompt: string, primary: Layer.Layer<Model>, fallback: Layer.Layer<Model>) =>
    Model.use((model) => model.complete(prompt)).pipe(
        Effect.withExecutionPlan(
            ExecutionPlan.make(
                { provide: primary, attempts: 3, while: ({ reason }: ModelError) => reason._tag === 'Throttled', schedule: backoff },
                { provide: fallback },
            ),
        ),
    );
```

- `Schedule.min` recurs at the shortest delay and ends with its last input, `Schedule.max` at the longest and with its first
- `Effect.retry({ schedule, while })` repeats a failure the predicate accepts, `Effect.repeat(probe, { until, schedule })` a success
- `Schedule.addDelay(({ input }) => …)` takes the next delay from the value or error just seen
- `Schedule.cron('0 2 * * *', 'UTC')` recurs by calendar, and `Cron.next`, `prev`, and `sequence` query one
- `Schedule.CurrentMetadata` gives the running attempt, count and elapsed time included
- `plan.captureRequirements` closes a plan over its services, `ExecutionPlan.merge` joins plans, and `onEvent` receives each attempt's outcome
