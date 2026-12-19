internal import Concurrency
internal import Foundation
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

enum StreamReply: Sendable {
    case chunk(Data)
    case terminal(Data)
    case failure(JSONRPCError)
}

final class StreamInbox: Sendable {
    private enum Phase {
        case waiting(Deferred<StreamReply>)
        case delivered(Deferred<StreamReply>, following: StreamReply?)
        case finished(Deferred<StreamReply>)
    }

    private let state = Mutex<Phase>(.waiting(Deferred()))

    func deliver(_ frame: StreamReply) {
        let reply = state.withLock { held -> Deferred<StreamReply>? in
            switch (held, frame) {
            case (.waiting(let reply), .chunk):
                held = .delivered(reply, following: nil)
                return reply
            case (.waiting(let reply), _):
                held = .finished(reply)
                return reply
            case (.delivered(let reply, nil), .chunk):
                held = .delivered(reply, following: .failure(JSONRPCError(.unexpected(.chunk))))
                return nil
            case (.delivered(let reply, nil), _):
                held = .delivered(reply, following: frame)
                return nil
            case (.delivered, _), (.finished, _): return nil
            }
        }
        reply?.resolve(frame)
    }

    func next(acknowledging previous: Bool) -> (reply: Deferred<StreamReply>, acknowledging: Bool) {
        let (reply, terminal, acknowledge) = state.withLock { held -> (Deferred<StreamReply>, StreamReply?, Bool) in
            switch held {
            case .delivered(_, let following) where previous:
                let reply = Deferred<StreamReply>()
                held = following == nil ? .waiting(reply) : .finished(reply)
                return (reply, following, following == nil)
            case .waiting(let reply), .delivered(let reply, _), .finished(let reply): return (reply, nil, false)
            }
        }
        _ = terminal.map(reply.resolve)
        return (reply, acknowledge)
    }
}

// --- [SEQUENCES] -----------------------------------------------------------------------

public struct ResponseStream<Item: Decodable & Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol {
        private var reader: Reader?

        fileprivate init(_ reader: Reader?) { self.reader = reader }

        public mutating func next() async throws(Failure) -> [Item]? { try await next(isolation: nil) }

        public mutating func next(isolation _: isolated (any Actor)?) async throws(Failure) -> [Item]? {
            do throws(Failure) {
                let value = try await reader?.next()
                reader = value == nil ? nil : reader
                return value
            } catch {
                reader = nil
                throw error
            }
        }
    }

    fileprivate final class Reader: Sendable {
        private enum Phase {
            case unclaimed
            case ready(acknowledging: Bool)
            case reading
            case finished
        }

        private let phase = Mutex(Phase.unclaimed)
        private let read: @Sendable (Bool) async throws(Failure) -> [Item]?

        init(_ read: @escaping @Sendable (Bool) async throws(Failure) -> [Item]?) { self.read = read }

        func claim() -> Reader? {
            phase.withLock { held in
                switch held {
                case .unclaimed:
                    held = .ready(acknowledging: false)
                    return self
                case .ready, .reading, .finished: return nil
                }
            }
        }

        func next() async throws(Failure) -> [Item]? {
            let previous = phase.withLock { held -> Bool? in
                switch held {
                case .ready(let acknowledging):
                    held = .reading
                    return acknowledging
                case .unclaimed, .reading, .finished: return nil
                }
            }
            switch previous {
            case let acknowledging?:
                let result = await Result(catching: { () async throws(Failure) in try await read(acknowledging) })
                return try phase.withLock { held throws(Failure) in
                    switch (held, result) {
                    case (.reading, .success(let value?)):
                        held = .ready(acknowledging: true)
                        return value
                    case (_, .success):
                        held = .finished
                        return nil
                    case (_, .failure(let error)):
                        held = .finished
                        throw error
                    }
                }
            case nil: return nil
            }
        }

        func finish() { phase.withLock { held in held = .finished } }
    }

    private let reader: Reader

    init(_ read: @escaping @Sendable (Bool) async throws(Failure) -> [Item]?) { reader = Reader(read) }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader.claim()) }

    func finish() { reader.finish() }
}

@available(*, unavailable) extension ResponseStream.AsyncIterator: Sendable {}
