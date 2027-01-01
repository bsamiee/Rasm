internal import Concurrency
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Responses<Item: Decodable & Sendable>: Sendable {
    let request: Request
    private let scope: Mutex<Result<Peer, JSONRPCError>?>
    private let reading = AsyncLock()
    private let chunks = ThrowingStream<[Item], JSONRPCError>.makeStream(bufferingPolicy: .bufferingOldest(1))

    init(on peer: Peer) {
        scope = Mutex(.success(peer))
        let arrival = chunks.continuation
        request = Request(
            receive: { envelope, phase throws(JSONRPCError) in
                switch (envelope.frame, try envelope.result([Item]?.self), phase) {
                case (.chunk, let items?, .unanswered) where !items.isEmpty, (.chunk, let items?, .granted) where !items.isEmpty: arrival.yield(items)
                case (.result, let items?, .unanswered):
                    arrival.yield(items)
                    arrival.finish()
                case (.result, nil, _): arrival.finish()
                default: throw .unexpected(envelope.frame)
                }
            }, finish: { arrival.finish(throwing: $0) })
    }

    private var peer: Peer? { get throws(JSONRPCError) { try scope.withLock(\.self)?.get() } }

    func next(within limit: Duration?) async throws(JSONRPCError) -> [Item]? {
        try await peer == nil
            ? nil
            : withTaskCancellationHandler { () async throws(JSONRPCError) in
                try await reading.withLock { () async throws(JSONRPCError) -> [Item]? in
                    do throws(JSONRPCError) {
                        let items = try await peer?.wire.clock.expiring(after: limit) { [self] () async throws(JSONRPCError) in
                            try JSONRPCError.checkCancellation()
                            try peer?.update { $0.acknowledge(request.id) }
                            var iterator = chunks.stream.makeAsyncIterator()
                            return try await iterator.next(isolation: nil)
                        }
                        try JSONRPCError.checkCancellation()
                        return try peer?.update { held in
                            held.deliver(request.id)
                            return items
                        }
                    } catch {
                        try abandon(throwing: error)?.raise()
                        return nil
                    }
                }
            } onCancel: {
                self.abandon(throwing: .cancelled)
            }
    }

    @discardableResult func abandon(throwing error: JSONRPCError? = nil) -> JSONRPCError? {
        let (owner, failure) = scope.withLock { current in
            let next: Result<Peer, JSONRPCError>? =
                switch (current, error) {
                case (_, nil): nil
                case (.success?, let error?): .failure(error)
                default: current
                }
            return (exchange(&current, with: next)?.success, next?.failure)
        }
        owner?.update { $0.abandon(request.id) }
        chunks.continuation.finish(throwing: failure)
        return failure
    }
}
