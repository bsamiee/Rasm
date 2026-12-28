import { Array, Deferred, Effect, Fiber, type FiberDiagnostics, Function, Latch, PartitionedSemaphore, Pool, Predicate, PubSub, Queue, Record, Semaphore, TxRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PRIMITIVES = Record.toEntries<string, Predicate.Predicate<unknown>>({
    Deferred: Deferred.isDeferred,
    'Effect.never': (value) => value === Effect.never,
    Latch: Latch.isLatch,
    PartitionedSemaphore: PartitionedSemaphore.isPartitionedSemaphore,
    Pool: Pool.isPool,
    PubSub: PubSub.isPubSub,
    Queue: Queue.isQueue,
    Semaphore: Semaphore.isSemaphore,
    Subscription: PubSub.isSubscription,
    TxRef: TxRef.isTxRef,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const fiberWaits = (blockedOn: FiberDiagnostics.Blocked['blockedOn'], onFiber: (id: number) => number | string = Function.identity) =>
    Array.flatMapNullishOr(Predicate.isSet(blockedOn) ? [...blockedOn] : Array.ensure(blockedOn), (target) => (Fiber.isFiber(target) ? onFiber(target.id) : PRIMITIVES.find(([, matches]) => matches(target))?.[0]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { fiberWaits };
