# [CONCURRENCY]

Custom executors, keyed task caches, replies matched by ID, `withTaskGroup` races, cancellation shields, continuations, priority escalation, and target isolation settings.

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
        if case .failure = outcome, inFlight[key]?.task == entry { inFlight[key] = nil }
        return try outcome.get()
    }
}
```

- Inserting `entry` into `inFlight` before `await entry.value` ensures immediate re-entrant callers join the same read
- Comparing `inFlight[key]?.task == entry` after `await` prevents evicting a newer generation stored while `entry` ran
- Cancelling a caller never cancels the shared `Task` and leaves that caller waiting for its value, with one caller or many

## [03]-[REPLIES_BY_ID]

Connections answering requests out of order hold one waiting reader per request ID. `Continuation` is `~Copyable` and no `Dictionary` value, so each request waits on a one-element `AsyncStream`, which ends by itself when its task is cancelled:

```swift
final class Replies<ID: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    private let waiting = Mutex<[ID: AsyncStream<Result<Value, Failure>>.Continuation]?>([:])

    func reply(to id: ID, ended: Failure, after send: () async throws(Failure) -> Void) async throws(Failure) -> Value {
        let (replies, reply) = AsyncStream<Result<Value, Failure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let isOpen = waiting.withLock { waiting in
            waiting?[id] = reply
            return waiting != nil
        }
        defer { waiting.withLock { _ = $0?.removeValue(forKey: id) } }
        guard isOpen else { throw ended }
        try await send()
        return try await (replies.first { _ in true } ?? .failure(ended)).get()
    }

    func resolve(_ id: ID, with outcome: Result<Value, Failure>) { waiting.withLock { $0?[id] }?.yield(outcome) }

    func close() { for reply in waiting.withLock({ $0.take() ?? [:] }).values { reply.finish() } }
}
```

- Registering ahead of `send` catches a reply arriving before `send` returns, and `.bufferingOldest(1)` drops a repeated one
- Cancellation, `close()`, and a request made after it each throw `ended`, as a stream without a value ends as `nil`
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

- Groups await every child before returning, so work never checking cancellation holds the race past its deadline
- Returning `nil` from the deadline child on cancellation guarantees a cancelled caller receives the work child's actual outcome
- `addImmediateTask` and `addImmediateTaskUnlessCancelled` run a child to its first suspension before they return
- `group.first(where:)` in a group closure isolated to an actor fails as a data race, so a `MainActor` default needs a `nonisolated` race function
- Bounded-width task groups seed `min(limit, items.count)` initial tasks, then submit one pending item per completed child via `for await`

## [05]-[CANCELLATION_SHIELDS_AND_THROWING_TEARDOWN]

`withTaskCancellationShield` hides task cancellation flags inside its scope so mandatory cleanup runs uninterrupted while leaving the outer `Task` cancelled. `defer` bodies cannot throw, so throwing teardown runs shielded after a `Result` captures the body outcome, and a teardown failure replaces the body's:

```swift
func withTeardown<Value: Sendable, E: Error>(body: () async throws(E) -> Value, teardown: () async throws(E) -> Void) async throws(E) -> Value {
    let outcome = await Result { () async throws(E) in try await body() }
    try await withTaskCancellationShield { () async throws(E) in try await teardown() }
    return try outcome.get()
}
```

- Inside `withTaskCancellationShield`, `Task.isCancelled` reads `false` and `clock.sleep` completes normally
- Child tasks spawned directly inside a shield begin uncancelled; `group.cancelAll()` still cancels children inside that group

## [06]-[CONTINUATIONS_AND_LOCK_ISOLATION]

Callback-based host APIs bridge into `async throws(E)` through `withContinuation(of:throwing:)`. Because `Continuation<Value, E>` is `~Copyable`, store `Optional(continuation)` in a `Mutex` so escaping or racing callbacks resume it once via `take()`:

```swift
func awaitHostCallback<Value: Sendable, E: Error>(
    errorType: E.Type = E.self, start: (@escaping @Sendable (Result<Value, E>) -> Void) -> Void, cancel: @Sendable () -> Void
) async throws(E) -> Value {
    try await withTaskCancellationHandler(
        operation: { () async throws(E) in
            try await withContinuation(of: Value.self, throwing: E.self) { continuation in
                let mailbox = Mutex<Continuation<Value, E>?>(continuation)
                start { result in mailbox.withLock { slot in slot.take() }?.resume(with: result) }
                if Task.isCancelled { cancel() }
            }
        }, onCancel: cancel)
}
```

- Closures refuse to consume a captured `Continuation`, so one entering `withLock` sits in a local `var` `Optional` that the body empties by `take()`
- Delegate-based APIs hold `private let pending = Mutex<Continuation<Value, E>?>(nil)` directly on the delegate object
- Store and register continuations before calling the asynchronous C start function so immediate synchronous callbacks never miss the slot
- `onCancel` runs ahead of `operation` in a task already cancelled, where a host has no request to stop, so a check after `start` cancels again
- `take()` leaves `nil`, so a late or repeated completion resumes nothing, and `cancel` can run twice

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

final class MutableBuffer { var payload: [UInt8] = [] }

@concurrent func processIsolated(_ buffer: sending MutableBuffer) async -> Int { buffer.payload.count }
```

- `sending` transfers a non-`Sendable` class instance when the caller performs zero reads or writes after the call
- Child tasks calling a static member or `init` of a generic `T` need `T: SendableMetatype`, which `Sendable` implies
- `: ~Sendable` stops inference on a struct, enum, or global-actor class, and any other class infers no `Sendable` without it
- `isolated deinit` schedules synchronous teardown on the owning actor or `@MainActor` executor when the final reference drops
- `Task { try await ... }` with its handle dropped fails as `NoUseUnstructuredThrowingTask`, so its body catches, or a caller awaits `value`

## [08]-[ISOLATION_AXES_AND_TARGET_SETTINGS]

Compiler isolation depends on target-level `swiftSettings`; verify build settings before diagnosing actor-crossing errors:

| [INDEX] | [SETTING]                  | [SWIFTPM_DECLARATION]                                      | [RUNTIME_EFFECT]                             |
| :-----: | :------------------------- | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | Nonisolated nonsending     | `.enableUpcomingFeature("NonisolatedNonsendingByDefault")` | Nonisolated `async` inherits caller actor    |
|  [02]   | Infer isolated conformance | `.enableUpcomingFeature("InferIsolatedConformances")`      | Isolated types conform on their actor        |
|  [03]   | Explicit Sendable error    | `.treatWarning("ExplicitSendable", as: .error)`            | Rejects missing `Sendable` on public types   |
|  [04]   | Default MainActor          | `.defaultIsolation(MainActor.self)`                        | App targets only; libraries stay nonisolated |

- `nonisolated struct Model: Codable` decodes off the main actor under `.defaultIsolation(MainActor.self)`, where a plain one conforms on `MainActor`
- Nonisolated `async` functions read their caller's actor as `#isolation`, and a `withTaskGroup` body only by capturing an `isolated` parameter
- `@concurrent` implies `nonisolated` and cannot combine with `@MainActor`, `isolated` parameters, or `@isolated(any)`
