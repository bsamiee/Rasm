# [STREAMS]

`AsyncSequence` primitive selection, `Observations`, `AsyncAlgorithms`, multi-producer back pressure, actor replay multicast, dynamic fan-in, continuous observation tokens, and typed stream failure propagation.

## [01]-[PRIMITIVES_AND_COMPOSITION]

Select the `AsyncSequence` primitive matching event delivery, back pressure, and termination:

| [INDEX] | [SOURCE_SHAPE]                             | [PRIMITIVE]                                              |
| :-----: | :----------------------------------------- | :------------------------------------------------------- |
|  [01]   | Host callback delivering events            | `AsyncStream.makeStream`, cleanup in `onTermination`     |
|  [02]   | `AsyncMessage` system notifications        | `NotificationCenter.messages(of:for:bufferSize:)`        |
|  [03]   | `@Observable` state changes                | `Observations { ... }`                                   |
|  [04]   | Producer paced by slow consumer            | `AsyncChannel` (`await send(_:)`)                        |
|  [05]   | Combining, debouncing, or batching streams | `merge`, `combineLatest`, `zip`, `debounce(for:clock:)`  |
|  [06]   | Stopping stream cleanly on cutoff signal   | `merge(items.map(Optional.some), stop.map { _ in nil })` |

```swift
@MainActor
func observeDebouncedTitles(
    for model: DocumentModel,
    clock: some Clock<Duration>,
) -> some AsyncSequence<String, Never> {
    Observations { model.title }
        .debounce(for: .milliseconds(150), clock: clock)
        .removeDuplicates()
}
```

- `flatMapLatest` traps with `Already have downstream continuation` when outer elements arrive back to back (AsyncAlgorithms 1.1.7)
- Cut a stream off with `merge(items.map(Optional.some), cutoff.map { _ in nil }).prefix { $0 != nil }.compactMap(\.self)`
- `reductions(into:_:)` over an `AsyncSequence` omits its seed (`[1, 2]` sums to `[1, 3]`), and the synchronous `Algorithms` form starts with it
- Pass `some Clock<Duration>` into `debounce(for:clock:)` and `AsyncTimerSequence` so tests drive streams deterministically without `Task.sleep`
- Keep one-shot operations as `async throws(E)` functions; reserve `AsyncSequence` for multi-value streams
- Pass `bufferSize:` to `NotificationCenter.messages(of:for:bufferSize:)` to bound memory under slow consumers
- `MainActorMessage` types (`NSApplication.DidBecomeActiveMessage`) have no `messages` sequence and take `addObserver(of:for:using:)`

## [02]-[MULTI_PRODUCER_AND_REPLAY_MULTICAST]

`MultiProducerSingleConsumerAsyncChannel` coordinates concurrent producers with bounded watermark back pressure and typed completion errors. For state-first replay across subscribers, an actor yields the latest state before storing each subscriber's continuation under lock:

```swift
actor BoundedIngestQueue<Packet: Sendable> {
    private var latest: Packet?
    private let lock = Mutex<[UUID: AsyncStream<Packet>.Continuation]?>([:])

    func registerAndReplay() -> AsyncStream<Packet> {
        let (stream, continuation) = AsyncStream<Packet>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let id = UUID()
        _ = latest.map { continuation.yield($0) }
        continuation.onTermination = { [weak self] _ in self?.lock.withLock { _ = $0?.removeValue(forKey: id) } }
        let finished = lock.withLock { $0?[id] = continuation; return $0 == nil }
        if finished { continuation.finish() }
        return stream
    }

    func publish(_ packet: Packet) {
        latest = packet
        lock.withLock { $0 ?? [:] }.values.forEach { _ = $0.yield(packet) }
    }

    func finish() { lock.withLock { $0.take() }?.values.forEach { $0.finish() } }
}
```

- Copying or taking the table under `Mutex.withLock` keeps `yield` and `finish` outside the critical section
- `bufferingPolicy: .bufferingNewest(n)` bounds memory when slow consumers fall behind bursty producers
- `yield` returns `.terminated` once the consumer cancels; long-running background producers inspect that result to exit promptly
- Teardown leaves the table `nil`, so a later subscriber ends after its replay, where an emptied table holds it waiting forever

## [03]-[BACK_PRESSURE_AND_DYNAMIC_FAN_IN]

Select buffering by whether producers can suspend or must drop stale events under load:

| [INDEX] | [PRODUCER_CONSTRAINT]                   | [CHANNEL_OR_OPERATOR]                              |
| :-----: | :-------------------------------------- | :------------------------------------------------- |
|  [01]   | Producers pacing at high/low marks      | `MultiProducerSingleConsumerAsyncChannel`          |
|  [02]   | Pull source buffering bounded lookahead | `.buffer(policy: .bounded(n))` (`AsyncAlgorithms`) |
|  [03]   | Coalescing latest state from callbacks  | `AsyncStream.makeStream(.bufferingNewest(1))`      |
|  [04]   | Keeping earliest events under burst     | `AsyncStream.makeStream(.bufferingOldest(n))`      |
|  [05]   | Shared multicast dropping slow readers  | `.share(bufferingPolicy: .bufferingLatest(n))`     |

```swift
func fanInSources<S: AsyncSequence<Int, Never> & Sendable>(_ sources: [S]) -> AsyncStream<Int> {
    let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let forwarder = Task {
        await withDiscardingTaskGroup { group in
            sources.forEach { source in
                group.addTask {
                    for await value in source { if case .terminated = continuation.yield(value) { break } }
                }
            }
        }
        continuation.finish()
    }
    continuation.onTermination = { _ in forwarder.cancel() }
    return stream
}
```

- Dynamic source arrays cannot pass to variadic `merge(_:_:)`; forward each source inside `withDiscardingTaskGroup`
- Starting the forwarding `Task` outside `AsyncStream.init` lets `onTermination` capture and cancel the task handle cleanly
- `AsyncChannel.send(_:)` suspends until a consumer calls `next()` or `finish()` resumes suspended senders
- `makeChannel(of:backpressureStrategy: .watermark(low:high:))` gives `takeChannel()` to the consumer, which iterates `elements()`
- Each added producer sends through `makeAdditionalSource()`, and a host callback resumes through `send(_:onProduceMore:)`
- `share()` defaults to `.bounded(1)`, so the slowest consumer paces the source, and a late consumer starts at the next element
- `share(bufferingPolicy:)` cancels upstream source iteration when the final consumer drops its iterator; cancel consumer tasks explicitly at teardown

## [04]-[CONTINUOUS_OBSERVATION_AND_TOKENS]

`withContinuousObservation(options:apply:)` subscribes to `@Observable` mutations outside views via a noncopyable `ObservationTracking.Token` whose `deinit` stops tracking automatically:

```swift
@MainActor
final class DocumentObserver {
    private var token: ObservationTracking.Token?

    func startObserving(_ model: DocumentModel, onChange: @escaping @MainActor (String) -> Void) {
        token = withContinuousObservation(options: .didSet) { [weak model] event in
            guard let model else { return }
            _ = (model.title, model.dirty)
            if event.matches(\DocumentModel.title) { onChange(model.title) }
        }
    }

    func stop() { token = nil }
}
```

- `ObservationTracking.Token` is `~Copyable`; assigning `nil` or replacing the stored property cancels the prior subscription
- `event.matches(\Root.property)` filters notifications down to the exact observed key path without string names
- `Observations { ... }` (`AsyncSequence`) coalesces synchronous property writes into one emission per suspension turn
- `untilFinished` stops `Observations` when its closure returns `.finish` or throws typed failure `E`

## [05]-[TYPED_FAILURES_AND_PROTOCOL_ACKS]

`AsyncSequence` carries primary associated types `(Element, Failure)`. Standard `AsyncThrowingStream` fixes `Failure == any Error`, so producers preserving typed failure `E` either emit `Result<Element, E>` over `AsyncStream` or implement a concrete `AsyncIteratorProtocol` with typed `next(isolation:)`:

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
func transferWithAcks(
    chunks: some AsyncSequence<[UInt8], Never>,
    acks: some AsyncSequence<Bool, Never>,
    send: ([UInt8]) async -> Void,
) async -> Bool {
    var ackIterator = acks.makeAsyncIterator()
    for await chunk in chunks {
        await send(chunk)
        guard (await ackIterator.next(isolation: #isolation)) == true else { return false }
    }
    return true
}
```

- `for try await` over `some AsyncSequence<Int, E>` infers `E` inside enclosing `do throws(E)`
- Rethrowing extensions (`reduce`, `first(where:)`, `contains(where:)`, `allSatisfy`) widen `Failure` to `any Error`; loop to keep `E`
- Non-throwing closures on `map`, `filter`, `compactMap`, `drop(while:)`, and `prefix(while:)` preserve `Failure`
- Subscribing to `acks` before calling `send` prevents missing fast synchronous or cross-task replies
- Never start an unstructured `Task` inside an `AsyncStream` builder without cancelling that handle in `onTermination`
