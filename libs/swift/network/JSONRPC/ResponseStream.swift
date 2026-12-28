private import Concurrency
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct ResponseStream<Item: Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var pull: (@Sendable () async throws(Failure) -> [Item]?)?

        public mutating func next() async throws(Failure) -> [Item]? { try await next(isolation: #isolation) }

        public mutating func next(isolation _: isolated (any Actor)?) async throws(Failure) -> [Item]? {
            let next = pull.take()
            let chunk = try await next?()
            pull = chunk.flatMap { _ in next }
            return chunk
        }
    }

    let pull: @Sendable () async throws(Failure) -> [Item]?

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(pull: pull) }
}

final class Responses<Item: Decodable & Sendable>: Sendable {
    private enum Demand { case initial, acknowledge }

    private let reading = AsyncLock()
    private let demand = Mutex<Demand?>(.initial)
    private let ended = Deferred<Void, JSONRPCError>()
    private let chunks = ThrowingStream<(items: [Item], isChunk: Bool), JSONRPCError>.makeStream(bufferingPolicy: .bufferingOldest(1))

    init() { chunks.continuation.onTermination = { [ended] _ in ended.resolve() } }

    func receive(_ envelope: Envelope) {
        do throws(JSONRPCError) {
            switch envelope.kind {
            case .result(_, let isChunk):
                let items = try envelope.value([Item]?.self, at: .result)
                switch (items.map { chunks.continuation.yield(($0, isChunk)) }, isChunk) {
                case (.dropped?, _), (nil, true): throw .unexpected(envelope.frame)
                case (_, false): chunks.continuation.finish()
                case (_, true): ()
                }
            case .failure: throw try envelope.failure()
            case .call: throw .unexpected(envelope.frame)
            }
        } catch { end(error) }
    }

    func end(_ error: JSONRPCError) { chunks.continuation.finish(throwing: error) }

    func finish() {
        demand.withLock { $0 = nil }
        chunks.continuation.finish()
    }

    func next(within limit: Duration?, on wire: Wire, acknowledge: @escaping @Sendable () async throws(JSONRPCError) -> Void) async throws(JSONRPCError) -> [Item]? {
        try await reading.withLock { () async throws(JSONRPCError) in
            let send: (@Sendable () async throws(JSONRPCError) -> Void)?
            switch demand.withLock(\.self) {
            case .acknowledge where !ended.isResolved:
                send = { [ended] () async throws(JSONRPCError) in
                    do throws(JSONRPCError) { try await Task.race(acknowledge, against: ended.outcome) } catch where ended.isResolved {}
                }
            case .initial, .acknowledge: send = nil
            case nil: return nil
            }
            do throws(JSONRPCError) {
                let chunk = try await wire.clock.expiring(after: limit) { [chunks] () async throws(JSONRPCError) in
                    try await send?()
                    var iterator = chunks.stream.makeAsyncIterator()
                    let chunk = try await iterator.next(isolation: nil)
                    try JSONRPCError.checkCancellation()
                    return chunk
                }
                return demand.withLock { held in
                    let received = held.flatMap { _ in chunk }
                    held = received?.isChunk == true ? .acknowledge : nil
                    return received?.items
                }
            } catch {
                finish()
                throw error
            }
        }
    }
}
