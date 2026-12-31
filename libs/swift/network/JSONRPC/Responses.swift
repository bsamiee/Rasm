internal import Concurrency

// --- [TYPES] ---------------------------------------------------------------------------

final class Responses<Item: Decodable & Sendable>: Sendable {
    private let reading = AsyncLock()
    private let chunks = AsyncStream<[Item]>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let ending = Deferred<Void, JSONRPCError>()
    private let peer: Peer

    init(on peer: Peer) { self.peer = peer }

    func receive(_ envelope: Envelope, in phase: Request.Phase) throws(JSONRPCError) {
        let items = try envelope.result([Item]?.self)
        switch (envelope.frame, items, phase) {
        case (.chunk, let items?, .unanswered) where !items.isEmpty, (.chunk, let items?, .granted) where !items.isEmpty: chunks.continuation.yield(items)
        case (.result, let items?, .unanswered):
            chunks.continuation.yield(items)
            finish()
        case (.result, nil, _): finish()
        default: throw .unexpected(envelope.frame)
        }
    }

    func next(within limit: Duration?, for id: Envelope.ID) async throws(JSONRPCError) -> [Item]? {
        do throws(JSONRPCError) {
            return try await reading.withLock { () async throws(JSONRPCError) in
                let items = try await peer.wire.clock.expiring(after: limit) { [chunks, ending, peer] () async throws(JSONRPCError) in
                    try JSONRPCError.checkCancellation()
                    peer.update { $0.acknowledge(id) }
                    var iterator = chunks.stream.makeAsyncIterator()
                    let items = await iterator.next(isolation: nil)
                    try JSONRPCError.checkCancellation()
                    try await (items == nil ? ending : nil)?.value()
                    return items
                }
                peer.update { $0.deliver(id) }
                return items
            }
        } catch {
            finish(error)
            peer.update { $0.abandon(id) }
            throw error
        }
    }

    func finish(_ error: JSONRPCError? = nil) {
        ending.resolve(with: error.map(Result.failure) ?? .success(()))
        chunks.continuation.finish()
    }
}
