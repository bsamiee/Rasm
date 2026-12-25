# [CONCURRENCY]

Custom executors, keyed task caches, replies matched by ID, `withTaskGroup` races, cancellation shields, callback bridges, priority escalation, and target isolation settings.

## [01]-[CUSTOM_SERIAL_AND_TASK_EXECUTORS]

Actors owning blocking C frameworks (`FSEvents`, `IONotificationPort`, `DispatchIO`, SQLite connections) isolate onto a private `DispatchSerialQueue` via `unownedExecutor` so callbacks invoke `assumeIsolated` without hopping onto the cooperative pool:

```swift
actor QueueBoundHost {
    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    init(label: String, qos: DispatchQoS = .userInitiated) { self.queue = DispatchSerialQueue(label: label, qos: qos) }

    nonisolated func enqueueFromCallback(_ body: @escaping @Sendable (isolated QueueBoundHost) -> Void) {
        queue.async { [self] in assumeIsolated(body) }
    }
}

@concurrent func runOnQueueExecutor(_ queue: DispatchSerialQueue, work: @Sendable () -> Int) async -> Int {
    await withTaskExecutorPreference(queue) { work() }
}
```

- `DispatchSerialQueue` conforms to `SerialExecutor` and `TaskExecutor`; `asUnownedSerialExecutor()` requires `unsafe` under `.strictMemorySafety()`
- Custom-executor actors execute on their own queue regardless of a caller's `withTaskExecutorPreference`
- `@concurrent` functions and structured children run on the enclosing `withTaskExecutorPreference` executor, which an inner `Task { }` drops
- `Task.isCancelled` reads `false` in a `queue.async` block or C callback, so blocking work runs through that preference and checks between calls
- Work a cancelled caller leaves on a queue goes on after that caller releases its lock, where work in the caller's own task ends first

## [02]-[ACTOR_COALESCED_TASK_CACHES]

Actors deduplicating concurrent I/O per key store in-flight `Task<Result<Value, E>, Never>` values before `await` so overlapping callers await one fetch. Stale-task checks protect failure eviction across re-entrant generations:

```swift
actor SharedResourceCache<Key: Hashable & Sendable, Value: Sendable, Failure: Error> {
    private var inFlight: [Key: (generation: UInt64, task: Task<Result<Value, Failure>, Never>)] = [:]

    func fetch(key: Key, generation: UInt64, loader: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let entry =
            switch inFlight[key] {
            case .some(let hit) where hit.generation == generation: hit.task
            case .some, .none: Task { await Result { () async throws(Failure) in try await loader() } }
            }
        inFlight[key] = (generation, entry)
        let outcome = await entry.value
        inFlight[key] =
            switch (outcome, inFlight[key]) {
            case (.failure, let current?) where current.task == entry: nil
            case (_, let current): current
            }
        return try outcome.get()
    }
}
```

- Inserting `entry` into `inFlight` before `await entry.value` ensures immediate re-entrant callers join the same read
- Comparing `inFlight[key]?.task == entry` after `await` prevents evicting a newer generation stored while `entry` ran
- Cancelling a caller never cancels the shared `Task` and leaves that caller waiting for its value, with one caller or many

## [03]-[REPLIES_BY_ID]

Connections answering out of order store a copyable `AsyncStream.Continuation` per outstanding request. A fresh ID gives sending, cancellation, and resolution one registration to release.

```swift
final class Replies<Value: Sendable, Failure: Error>: Sendable {
    private let waiting = Mutex<[UUID: AsyncStream<Result<Value, Failure>>.Continuation]?>([:])

    func reply(ended: Failure, after send: (UUID) async throws(Failure) -> Void) async throws(Failure) -> Value {
        let id = UUID()
        let (replies, reply) = AsyncStream<Result<Value, Failure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        try (waiting.withLock { $0?[id] = reply }.map(Result<Void, Failure>.success) ?? .failure(ended)).get()
        defer { waiting.withLock { $0?.removeValue(forKey: id) }?.finish() }
        try await send(id)
        return try await (replies.first { _ in true } ?? .failure(ended)).get()
    }

    func resolve(_ id: UUID, with outcome: Result<Value, Failure>) {
        let reply = waiting.withLock { $0?.removeValue(forKey: id) }
        reply?.yield(outcome)
        reply?.finish()
    }

    func close() { waiting.withLock { $0.take() ?? [:] }.values.forEach { $0.finish() } }
}
```

- Register before `send` so an early reply reaches its buffer. Remove the registration before publishing its terminal result
- Translate an empty stream to the failure the API promises. Distinguish cancellation and transport closure when callers recover differently
- Group children have no handle, so a served call its peer can cancel runs in a `Task` stored by ID, which its group child awaits
- Children awaiting such a task cancel it in `withTaskCancellationHandler`, as cancelling a group never reaches an unstructured `Task`

## [04]-[TYPED_TASK_GROUP_RACING_AND_DEADLINES]

`withTaskGroup` races concurrent operations against a clock deadline or rival heartbeat without spawning unmanaged tasks. Returning `Result<Value, E>?` keeps failure types exact across the group boundary:

```swift
func raceWithDeadline<Value: Sendable, E: Error>(
    timeout: Duration, expired: E, clock: some Clock<Duration>, operation: @escaping @Sendable () async throws(E) -> Value
) async throws(E) -> Value {
    try await withTaskGroup(of: Result<Value, E>?.self) { group in
        group.addTask(name: "work") { await Result { () async throws(E) in try await operation() } }
        group.addTask(name: "deadline") { (try? await clock.sleep(for: timeout)).map { .failure(expired) } }
        defer { group.cancelAll() }
        return await group.first { $0 != nil }.flatMap(\.self) ?? .failure(expired)
    }.get()
}
```

- Groups join every child before returning, so a child that ignores cancellation (`await task.value`, a shielded call) outlasts the deadline
- Work that ignores cancellation runs in a `Task` finishing a stream, and the group races a read of that stream, which ends once cancelled
- Deadlines on local work (a child process, a socket peer) take `SuspendingClock`, as `ContinuousClock` counts sleep and fails them on wake
- Compare the work's finish instant with the deadline when policy depends on timing. Omit the timer's result when its sleep is cancelled
- Ordered concurrent mapping refills one slot per completion. Return a complete result on success and model skipped work when admission can stop early
- `addImmediateTask` and `addImmediateTaskUnlessCancelled` run a child to its first suspension before they return
- `group.first(where:)` in a group closure isolated to an actor fails as a data race, so a `MainActor` default needs a `nonisolated` race function
- Queues counting a running call at its arrival free that place in one `defer`, cancelled before its start included, or lost places stop the queue
- Bounded-width task groups seed `min(limit, items.count)` initial tasks, then submit one pending item per completed child

## [05]-[CANCELLATION_SHIELDS_AND_THROWING_TEARDOWN]

`withTaskCancellationShield` hides task cancellation flags inside its scope so mandatory cleanup runs uninterrupted while leaving the outer `Task` cancelled. `defer` bodies cannot throw, so a cleanup that can fail (a temporary folder, a descriptor) runs shielded after a `Result` captures the body outcome, and `combine:` keeps both failures:

```swift
func withTeardown<Value, Failure: Error>(
    body: () async throws(Failure) -> Value, teardown: () async throws(Failure) -> Void, combine: (Failure, Failure) -> Failure
) async throws(Failure) -> Value {
    let outcome = await Result { () async throws(Failure) in try await body() }
    let cleanup = await withTaskCancellationShield { await Result { () async throws(Failure) in try await teardown() } }
    return switch (outcome, cleanup) {
    case (.success(let value), .success): value
    case (.failure(let failure), .success), (.success, .failure(let failure)): throw failure
    case (.failure(let operation), .failure(let cleanup)): throw combine(operation, cleanup)
    }
}
```

- Cleanup failures replacing the body's lose the cause a caller acts on, so `combine:` builds one failure holding both

- Inside `withTaskCancellationShield`, `Task.isCancelled` reads `false` and `clock.sleep` completes normally
- Child tasks spawned directly inside a shield begin uncancelled; `group.cancelAll()` still cancels children inside that group

## [06]-[CALLBACK_BRIDGES]

Callback-based host APIs bridge into `async throws(E)` through a one-element `AsyncStream`, which holds a callback arriving before the await, drops a repeated one, and ends when its task is cancelled:

```swift
func awaitHostCallback<Value: Sendable, E: Error>(
    ended: E, start: (@escaping @Sendable (Result<Value, E>) -> Void) -> Void, cancel: @escaping @Sendable () -> Void
) async throws(E) -> Value {
    let (results, sink) = AsyncStream<Result<Value, E>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    sink.onTermination = { termination in
        switch termination {
        case .cancelled: cancel()
        case .finished: ()
        @unknown default: ()
        }
    }
    start {
        sink.yield($0)
        sink.finish()
    }
    return try await (results.first { _ in true } ?? .failure(ended)).get()
}
```

- Delegate-based APIs hold the stream's `Continuation` as a `let` on the delegate object, which is `Sendable` and `Copyable`
- Make the stream and set `onTermination` before calling the start function, so an immediate synchronous callback lands in its buffer
- `onTermination` observes stream termination. A task cancelled before stream consumption can still call `start`
- Record a registration as starting before the call that attaches it, so an end arriving meanwhile stops its handle once there is one
- Cancel handles after releasing the state lock

## [07]-[PRIORITY_ESCALATION_AND_REGION_ISOLATION]

`withTaskPriorityEscalationHandler` reacts when a higher-priority caller awaits a background task, boosting underlying worker threads or Mach QoS bands dynamically. Region isolation checks run during SIL passes (`swiftc -emit-sil`), catching shared aliases missed by `-typecheck`:

```swift
func runEscalatableWork(priorityBridge: @escaping @Sendable (TaskPriority) -> Void, work: @Sendable () async -> Int) async -> Int {
    await withTaskPriorityEscalationHandler {
        await work()
    } onPriorityEscalated: { _, newPriority in
        priorityBridge(newPriority)
    }
}

final class Frame {
    let payload: [UInt8]
    init(payload: [UInt8]) { self.payload = payload }
}

@concurrent func processIsolated(_ frame: sending Frame) async -> Int { frame.payload.count }
```

- Keep priority changes idempotent because the handler receives the current priority at installation
- `sending` transfers an isolation region. Transfer is valid when no remaining use can access its non-`Sendable` aliases
- Return a `Sendable` projection from `Mutex.withLock`, or move a disconnected value out of its `inout sending` storage with `take()`
- Child tasks calling a static member or `init` of a generic `T` need `T: SendableMetatype`, which `Sendable` implies
- `: ~Sendable` stops inference on a struct, enum, or global-actor class, and any other class infers no `Sendable` without it
- `isolated deinit` schedules synchronous teardown on the owning actor or `@MainActor` executor when the final reference drops
- `Task { try await ... }` with its handle dropped fails as `NoUseUnstructuredThrowingTask`, so its body catches, or a caller awaits `value`

## [08]-[ISOLATION_DEFAULTS]

Target settings (`swift:build`), protocols, and superclasses decide where unmarked declarations run:

| [INDEX] | [DEFAULT]                           | [UNMARKED_DECLARATIONS]                                   |
| :-----: | :---------------------------------- | :-------------------------------------------------------- |
|  [01]   | `NonisolatedNonsendingByDefault`    | Nonisolated `async` functions run on their caller's actor |
|  [02]   | `InferIsolatedConformances`         | Conformances of isolated types hold on their actor        |
|  [03]   | `.defaultIsolation(MainActor.self)` | Every declaration of the target runs on `MainActor`       |
|  [04]   | `@MainActor` protocol or superclass | Members of a type whose declaration lists it run there    |

- `nonisolated struct Model: Codable` decodes off the main actor under a `MainActor` default, where a plain one conforms on `MainActor`
- Nonisolated `async` functions read their caller's actor as `#isolation`, and a `withTaskGroup` body only by capturing an `isolated` parameter
- `@concurrent` implies `nonisolated` and cannot combine with `@MainActor`, `isolated` parameters, or `@isolated(any)`
- Actors conform to global-actor-isolated protocols and infer no `@MainActor` from a protocol or property wrapper, so their statics stay nonisolated
