internal import Concurrency
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

final class Responses<Item: Decodable & Sendable>: Sendable {
    private let reading = AsyncLock()
    private let chunks = ThrowingStream<[Item], JSONRPCError>.makeStream()

    func receive(_ envelope: Envelope, in phase: Request.Phase) throws(JSONRPCError) {
        let items = try envelope.result([Item]?.self)
        switch (envelope.frame, items, phase) {
        case (.chunk, let items?, .unanswered) where !items.isEmpty, (.chunk, let items?, .granted) where !items.isEmpty: chunks.continuation.yield(items)
        case (.result, let items?, .unanswered):
            chunks.continuation.yield(items)
            chunks.continuation.finish()
        case (.result, nil, _): chunks.continuation.finish()
        default: throw .unexpected(envelope.frame)
        }
    }

    func finish(_ error: JSONRPCError? = nil) { chunks.continuation.finish(throwing: error) }

    func next(within limit: Duration?, for id: Envelope.ID, on peer: Peer) async throws(JSONRPCError) -> [Item]? {
        do throws(JSONRPCError) {
            return try await reading.withLock { () async throws(JSONRPCError) in
                peer.update { $0.acknowledge(id) }
                let items = try await peer.wire.clock.expiring(after: limit) { [chunks] () async throws(JSONRPCError) in
                    var iterator = chunks.stream.makeAsyncIterator()
                    let items = try await iterator.next(isolation: nil)
                    try JSONRPCError.checkCancellation()
                    return items
                }
                peer.update { $0.deliver(id) }
                return items
            }
        } catch {
            finish()
            peer.update { $0.abandon(id) }
            throw error
        }
    }
}
