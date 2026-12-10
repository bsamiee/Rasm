# [CONCURRENCY]

Swift 6.4 isolation selection, structured `withTaskGroup` shells, custom serial executors, task executor preferences, actor task coalescing, cancellation shields, continuations, and priority escalation.

## [01]-[ISOLATION_AND_TASK_GROUPS]

Select isolation and synchronization primitives by whether state is shared and whether updates suspend:

| [INDEX] | [STATE_SHAPE]                              | [FORM]                                           |
| :-----: | :----------------------------------------- | :----------------------------------------------- |
|  [01]   | Immutable or unshared values               | `Sendable` values and nonisolated functions      |
|  [02]   | UI-bound observable or main-thread state   | `@MainActor` types and functions                 |
|  [03]   | Shared mutable state whose updates suspend | `actor`                                          |
|  [04]   | Shared state updated synchronously         | `Mutex` or `Atomic` in a `final class: Sendable` |
|  [05]   | Synchronous shared state on copyable value | `OSAllocatedUnfairLock`                          |
|  [06]   | CPU-bound work off caller actor            | `@concurrent` function                           |
|  [07]   | Disconnected non-`Sendable` transfer       | `sending` parameter or result                    |

Pure cores emit effects as data; shells execute them concurrently through injected value dependencies and typed `Result` outcomes inside `withTaskGroup`:

```swift
struct Gateway: Sendable {
    var charge: @Sendable (Order.ID, Decimal) async throws(Declined) -> Receipt
}

func settle(_ orders: [Order], through gateway: Gateway) async -> [Order.ID: Result<Receipt, Declined>] {
    await withTaskGroup { group in
        for order in orders {
            group.addTask { (order.id, await Result { () async throws(Declined) in try await gateway.charge(order.id, order.total) }) }
        }
        return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}
```

- Throwing task groups fix their error type to `any Error`; wrap child throws in `Result { () async throws(E) in ... }` to preserve `E`
- `Task.immediate` runs synchronously up to its first suspension before yielding to an executor
- Ban `DispatchSemaphore.wait()` in async code and `DispatchQueue.main.sync`; coordinate with `await`, actors, `Mutex`, and `withTaskGroup`

## [02]-[CUSTOM_SERIAL_AND_TASK_EXECUTORS]

Actors owning blocking C frameworks (`FSEvents`, `IONotificationPort`, `DispatchIO`, SQLite connections) isolate onto a private `DispatchSerialQueue` via `unownedExecutor` so callbacks invoke `assumeIsolated` without hopping onto the cooperative pool:

```swift
actor QueueBoundHost {
    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    init(label: String, qos: DispatchQoS = .userInitiated) {
        self.queue = DispatchSerialQueue(label: label, qos: qos)
    }

    nonisolated func enqueueFromCallback(_ body: @escaping @Sendable (isolated QueueBoundHost) -> Void) {
        queue.async { [self] in assumeIsolated(body) }
    }
}

@concurrent
func runOnQueueExecutor(_ queue: DispatchSerialQueue, work: @Sendable () -> Int) async -> Int {
    await withTaskExecutorPreference(queue) { work() }
}
```

- `DispatchSerialQueue` conforms to `SerialExecutor` and `TaskExecutor`; `asUnownedSerialExecutor()` requires `unsafe` under `.strictMemorySafety()`
- Custom-executor actors execute on their own queue regardless of a caller's `withTaskExecutorPreference`
- Nonisolated `@concurrent` functions inherit the enclosing `withTaskExecutorPreference` executor or `Task(executorPreference:)` queue
- `UnownedTaskExecutor` is `Equatable`, `Hashable`, `Sendable`, and `BitwiseCopyable` for executor identity checks

## [03]-[ACTOR_COALESCED_TASK_CACHES]

Actors deduplicating concurrent I/O per key store in-flight `Task<Result<Value, E>, Never>` values before `await` so overlapping callers await one fetch. Stale-task checks protect failure eviction across re-entrant generations:

```swift
actor SharedResourceCache<Key: Hashable & Sendable, Value: Sendable, Failure: Error> {
    private var inFlight: [Key: (generation: UInt64, task: Task<Result<Value, Failure>, Never>)] = [:]

    func fetch(key: Key, generation: UInt64, loader: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let entry = switch inFlight[key] {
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
- Wrapping `loader` inside `Result { () async throws(Failure) in ... }` preserves `Failure` through `Task<..., Never>`
- Cancelling one caller's task does not cancel the shared `Task` when siblings still await `entry.value`

## [04]-[TYPED_TASK_GROUP_RACING_AND_DEADLINES]

`withTaskGroup` races concurrent operations against a clock deadline or rival heartbeat without spawning unmanaged tasks. Returning `Result<Value, E>?` keeps failure types exact across the group boundary:

```swift
func raceWithDeadline<Value: Sendable, E: Error>(
    timeout: Duration,
    expired: E,
    clock: some Clock<Duration>,
    operation: @escaping @Sendable () async throws(E) -> Value,
) async throws(E) -> Value {
    try await withTaskGroup(of: Result<Value, E>?.self) { group in
        group.addTask(name: "work") { await Result { () async throws(E) in try await operation() } }
        group.addTask(name: "deadline") {
            do { try await clock.sleep(for: timeout); return .failure(expired) }
            catch { return nil }
        }
        defer { group.cancelAll() }
        for await case let outcome? in group { return outcome }
        return .failure(expired)
    }.get()
}
```

- `defer { group.cancelAll() }` cancels the losing child as soon as the winning child yields
- Groups await every child before returning, so work never checking cancellation holds the race past its deadline
- Returning `nil` from the deadline child on cancellation guarantees a cancelled caller receives the work child's actual outcome
- `addImmediateTask(name:operation:)` and `addImmediateTaskUnlessCancelled` start synchronous work up to the first suspension immediately
- Bounded-width task groups seed `min(limit, items.count)` initial tasks, then submit one pending item per completed child via `for await`

## [05]-[CANCELLATION_SHIELDS_AND_THROWING_TEARDOWN]

`withTaskCancellationShield` hides task cancellation flags inside its scope so mandatory cleanup runs uninterrupted while leaving the outer `Task` cancelled. Capture the body outcome into a `Result`, run shielded teardown, and rethrow in order:

```swift
func withShieldedTeardown<Value: Sendable, E: Error>(
    body: () async throws(E) -> Value,
    teardown: () async throws(E) -> Void,
) async throws(E) -> Value {
    let outcome = await Result { () async throws(E) in try await body() }
    try await withTaskCancellationShield { () async throws(E) in try await teardown() }
    return try outcome.get()
}
```

- Inside `withTaskCancellationShield`, `Task.isCancelled` reads `false` and `clock.sleep` completes normally
- Child tasks spawned directly inside a shield begin uncancelled; `group.cancelAll()` still cancels children inside that group
- Non-throwing async cleanup uses `defer { await withTaskCancellationShield { await closeQuietly() } }`
- `withTaskCancellationHandler` runs `onCancel` immediately before `operation` if the task is already cancelled

## [06]-[CONTINUATIONS_AND_LOCK_ISOLATION]

Callback-based host APIs bridge into `async throws(E)` through `withContinuation(of:throwing:)`. Because `Continuation<Value, E>` is `~Copyable`, store `Optional(continuation)` in a `Mutex` so escaping or racing callbacks resume it once via `take()`:

```swift
func awaitHostCallback<Value: Sendable, E: Error>(
    errorType: E.Type = E.self,
    start: (@escaping @Sendable (Result<Value, E>) -> Void) -> Void,
    cancel: @Sendable () -> Void,
) async throws(E) -> Value {
    try await withTaskCancellationHandler(
        operation: { () async throws(E) in
            try await withContinuation(of: Value.self, throwing: E.self) { continuation in
                let mailbox = Mutex<Continuation<Value, E>?>(continuation)
                start { result in mailbox.withLock { slot in slot.take() }?.resume(with: result) }
            }
        },
        onCancel: cancel,
    )
}
```

- Always resume outside `Mutex.withLock` by returning `slot.take()` first, preventing deadlocks if `resume` triggers synchronous callbacks
- Delegate-based APIs hold `private let pending = Mutex<Continuation<Value, E>?>(nil)` directly on the delegate object
- Store and register continuations before calling the asynchronous C start function so immediate synchronous callbacks never miss the slot
- Never resume a `Continuation` twice; `take()` leaves `nil` so late completions become safe no-ops

## [07]-[PRIORITY_ESCALATION_AND_REGION_ISOLATION]

`withTaskPriorityEscalationHandler` reacts when a higher-priority caller awaits a background task, boosting underlying worker threads or Mach QoS bands dynamically. Region isolation checks run during SIL passes (`swiftc -emit-sil`), catching shared aliases missed by `-typecheck`:

```swift
func runEscalatableWork(
    priorityBridge: @escaping @Sendable (TaskPriority) -> Void,
    work: @Sendable () async -> Int,
) async -> Int {
    await withTaskPriorityEscalationHandler { await work() }
        onPriorityEscalated: { _, newPriority in priorityBridge(newPriority) }
}

final class MutableBuffer { var payload: [UInt8] = [] }

@concurrent
func processIsolated(_ buffer: sending MutableBuffer) async -> Int { buffer.payload.count }
```

- `sending` transfers a non-`Sendable` class instance when the caller performs zero reads or writes after the call
- Declare `: ~Sendable` on reference types that must never implicitly conform to `Sendable` across module boundaries
- `isolated deinit` schedules synchronous teardown on the owning actor or `@MainActor` executor when the final reference drops
- Enable `NoUseUnstructuredThrowingTask` as an error so unawaited `Task { try await ... }` calls never drop errors silently

## [08]-[ISOLATION_AXES_AND_TARGET_SETTINGS]

Compiler isolation depends on target-level `swiftSettings`; verify build settings before diagnosing actor-crossing errors:

| [INDEX] | [SETTING]                  | [SWIFTPM_DECLARATION]                                      | [RUNTIME_EFFECT]                               |
| :-----: | :------------------------- | :--------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Swift 6 mode               | `.swiftLanguageMode(.v6)`                                  | Complete data-race and region isolation checks |
|  [02]   | Nonisolated nonsending     | `.enableUpcomingFeature("NonisolatedNonsendingByDefault")` | Nonisolated `async` inherits caller actor      |
|  [03]   | Infer isolated conformance | `.enableUpcomingFeature("InferIsolatedConformances")`      | Isolated types conform on their actor          |
|  [04]   | Explicit Sendable error    | `.treatWarning("ExplicitSendable", as: .error)`            | Rejects missing `Sendable` on public types     |
|  [05]   | Default MainActor          | `.defaultIsolation(MainActor.self)`                        | App targets only; libraries stay nonisolated   |

- Mark `nonisolated struct Model: nonisolated Codable` when apps with `.defaultIsolation(MainActor.self)` decode models off-main
- Forward caller isolation explicitly via `isolated (any Actor)? = #isolation` in generic async adapters
- `@concurrent` implies `nonisolated` and cannot combine with `@MainActor`, `isolated` parameters, or `@isolated(any)`
- Static methods on actors do not inherit actor isolation unless explicitly annotated `@MainActor` or taking `isolated Self`
