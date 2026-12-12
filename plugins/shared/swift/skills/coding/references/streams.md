# [STREAMS]

`AsyncSequence` primitive selection, `Observations`, `AsyncAlgorithms`, replay multicast, back pressure, dynamic fan-in, continuous observation tokens, and typed stream failure propagation.

## [01]-[PRIMITIVES_AND_COMPOSITION]

Select the `AsyncSequence` primitive matching event delivery, back pressure, and termination:

| [INDEX] | [SOURCE_SHAPE]                         | [PRIMITIVE]                                          |
| :-----: | :------------------------------------- | :--------------------------------------------------- |
|  [01]   | Host callback delivering events        | `AsyncStream.makeStream`, cleanup in `onTermination` |
|  [02]   | `AsyncMessage` system notifications    | `NotificationCenter.messages(of:for:bufferSize:)`    |
|  [03]   | Producer paced by slow consumer        | `AsyncChannel` (`await send(_:)`)                    |
|  [04]   | Stream ended by another stream's event | `merge` with that stream mapped to `nil`             |
|  [05]   | Each request produces the next element | `AsyncStream(unfolding:onCancel:)`                  |

```swift
@MainActor func observeDebouncedTitles(for model: DocumentModel, clock: some Clock<Duration>) -> some AsyncSequence<String, Never> {
    Observations { model.title }.debounce(for: .milliseconds(150), clock: clock).removeDuplicates()
}
```

- `flatMapLatest` crashes on quick switches where its `startInnerTask` writes state outside its lock; replace one forwarding `Task` per outer element
- `flatMapLatest` keeps its tasks and inner iterator after a `break`, and drops an outer failure thrown while no `next()` waits
- Cut a stream off with `merge(items.map(Optional.some), cutoff.map { _ in nil }).prefix { $0 != nil }.compactMap(\.self)`
- `reductions(into:_:)` over an `AsyncSequence` omits its seed (`[1, 2]` sums to `[1, 3]`), and the synchronous `Algorithms` form starts with it
- Pass `some Clock<Duration>` into `debounce(for:clock:)` and `AsyncTimerSequence` so tests drive streams deterministically without `Task.sleep`
- Pass `bufferSize:` to `NotificationCenter.messages(of:for:bufferSize:)` to bound memory under slow consumers
- `MainActorMessage` types (`NSApplication.DidBecomeActiveMessage`) have no `messages` sequence and take `addObserver(of:for:using:)`

## [02]-[REPLAY_MULTICAST]

`share()` replays nothing, so readers needing the latest value first register under the lock that orders publishing, and the table `onTermination` edits has a second lock that no `yield` runs under:

```swift
final class Replay<Element: Sendable>: Sendable {
    private let latest = Mutex<Element?>(nil)
    private let readers = Mutex<[UUID: AsyncStream<Element>.Continuation]?>([:])

    func stream() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.readers.withLock { _ = $0?.removeValue(forKey: id) } }
        let isOpen = latest.withLock { latest in
            if let latest { continuation.yield(latest) }
            return readers.withLock { readers in
                readers?[id] = continuation
                return readers != nil
            }
        }
        if !isOpen { continuation.finish() }
        return stream
    }

    func publish(_ element: Element) {
        latest.withLock { latest in
            latest = element
            for reader in readers.withLock({ $0 ?? [:] }).values { reader.yield(element) }
        }
    }

    func finish() { for reader in readers.withLock({ $0.take() ?? [:] }).values { reader.finish() } }
}
```

- Yielding outside every lock lets publishers deliver out of order, so a reader can end on an older value than `latest`
- `finish()` runs `onTermination` before it returns, so calling it inside `withLock` kills the process when that handler takes the same lock
- `yield` returns `.terminated` once the consumer cancels; long-running background producers inspect that result to exit promptly
- Teardown leaves the table `nil`, so a later reader ends after its replay, where an emptied table holds it waiting forever

## [03]-[BACK_PRESSURE_AND_DYNAMIC_FAN_IN]

Select buffering by whether producers can suspend or must drop stale events under load:

| [INDEX] | [PRODUCER_CONSTRAINT]                   | [CHANNEL_OR_OPERATOR]                              |
| :-----: | :-------------------------------------- | :------------------------------------------------- |
|  [01]   | Producers pacing at high/low marks      | `MultiProducerSingleConsumerAsyncChannel`          |
|  [02]   | Pull source buffering bounded lookahead | `.buffer(policy: .bounded(n))` (`AsyncAlgorithms`) |
|  [03]   | Coalescing latest state from callbacks  | `makeStream(bufferingPolicy: .bufferingNewest(1))` |
|  [04]   | Keeping earliest events under burst     | `makeStream(bufferingPolicy: .bufferingOldest(n))` |
|  [05]   | Shared multicast dropping slow readers  | `.share(bufferingPolicy: .bufferingLatest(n))`     |

```swift
func fanInSources<S: AsyncSequence<Int, Never> & Sendable>(_ sources: [S]) -> AsyncStream<Int> {
    let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let forwarder = Task {
        await withDiscardingTaskGroup { group in
            for source in sources { group.addTask { for await value in source { if case .terminated = continuation.yield(value) { break } } } }
        }
        continuation.finish()
    }
    continuation.onTermination = { _ in forwarder.cancel() }
    return stream
}
```

- Dynamic source arrays cannot pass to variadic `merge(_:_:)`; forward each source inside `withDiscardingTaskGroup`
- Use a latest-value buffer where queued snapshots can be dropped under load. Debounce where a quiet interval determines delivery
- Starting the forwarding `Task` outside `AsyncStream.init` lets `onTermination` capture and cancel the task handle cleanly
- `AsyncChannel.send(_:)` suspends until a consumer calls `next()` or `finish()` resumes suspended senders
- `makeChannel(of:backpressureStrategy: .watermark(low:high:))` gives `takeChannel()` to the consumer, which iterates `elements()`
- Each added producer sends through `makeAdditionalSource()`, and a host callback resumes through `send(_:onProduceMore:)`
- `share()` defaults to `.bounded(1)`, so the slowest consumer paces the source
- `for await` over `source.share()` itself leaks its iteration task and base iterator however that loop ends, so `let shared` holds it first
- Cancelling a last consumer waiting for an element leaks both under `.bounded`, so it ends through `break` or a finished source

## [04]-[CONTINUOUS_OBSERVATION_AND_TOKENS]

`withContinuousObservation(options:apply:)` subscribes to an `@Observable` class (`DocumentModel` with `title` and `dirty`) outside views, and its noncopyable `ObservationTracking.Token` stops tracking in `deinit`:

```swift
@MainActor final class DocumentObserver {
    private var token: ObservationTracking.Token?

    func startObserving(_ model: DocumentModel, onChange: @escaping @MainActor (String) -> Void) {
        token = withContinuousObservation(options: .didSet) { [weak model] event in
            guard let model else { return }
            _ = (model.title, model.dirty)
            if event.kind == .initial || event.matches(\DocumentModel.title) { onChange(model.title) }
        }
    }

    func stop() { token = nil }
}
```

- `ObservationTracking.Token` is `~Copyable`; assigning `nil` or replacing the stored property cancels the prior subscription
- `apply` first runs after its caller's turn with `kind` `.initial`, where `matches` answers `false` even for a write made since the subscription
- `event.matches(\Root.property)` tells which property changed, and writes within one turn arrive as one event holding the last value
- `Observations { ... }` (`AsyncSequence`) coalesces synchronous property writes into one emission per suspension turn
- `untilFinished` stops `Observations` when its closure returns `.finish` or throws typed failure `E`

## [05]-[TYPED_FAILURES_AND_PROTOCOL_ACKS]

`AsyncSequence` carries primary associated types `(Element, Failure)`. Standard `AsyncThrowingStream` fixes `Failure == any Error`, so a typed failure `E` comes from `mapError(_:)` (`AsyncAlgorithms`), from `Result<Element, E>` elements over `AsyncStream`, or from a concrete `AsyncIteratorProtocol` with typed `next(isolation:)`:

```swift
struct TypedPacketSequence<Source: AsyncIteratorProtocol<Data, E>, E: Error>: AsyncSequence, AsyncIteratorProtocol {
    var source: Source
    let truncatedError: E

    func makeAsyncIterator() -> Self { self }

    mutating func next(isolation actor: isolated (any Actor)?) async throws(E) -> Int? {
        guard let frame = try await source.next(isolation: actor) else { return nil }
        guard frame.count >= 4 else { throw truncatedError }
        return frame.count
    }
}
```

Protocol acknowledgements read `next(isolation: #isolation)` directly on an `AsyncIterator` inside `for await` so non-`Sendable` closures and iterators stay on caller isolation without crossing `@concurrent` `AsyncSequence` predicates:

```swift
func transfer(chunks: some AsyncSequence<[UInt8], Never>, acks: some AsyncSequence<Bool, Never>, send: ([UInt8]) async -> Void) async -> Bool {
    var ackIterator = acks.makeAsyncIterator()
    for await chunk in chunks {
        await send(chunk)
        guard (await ackIterator.next(isolation: #isolation)) == true else { return false }
    }
    return true
}
```

- `reduce`, `first(where:)`, `contains(where:)`, and `allSatisfy(_:)` rethrow a stream's `Failure` as `any Error`
- Those members over a stream failing with `E` crash the compiler inside `throws(E)`, `try?`, and a plain `do`-`catch`, so `for try await` reads it
- For a sendable stream consumed by an actor, `await events.reduce(into: ()) { @Sendable _, event in await self.apply(event) }` awaits each actor-owned update
- `prefix(while:)` over a failing stream is itself a throwing call and crashes in those places, while its elements keep `Failure`
- `map`, `filter`, `compactMap`, and `drop(while:)` keep `Failure` under a closure that never throws, and widen it to `any Error` under one that does
- Subscribing to `acks` before calling `send` prevents missing fast synchronous or cross-task replies
