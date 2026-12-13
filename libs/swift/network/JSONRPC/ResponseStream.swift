internal import Concurrency
internal import Encoding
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
        case waiting
        case delivered
        case finished
    }

    private let state = Mutex<(reply: Deferred<StreamReply>, phase: Phase, following: StreamReply?)>((Deferred(), .waiting, nil))

    func deliver(_ frame: StreamReply) {
        let reply = state.withLock { held -> Deferred<StreamReply>? in
            switch (held.phase, frame) {
            case (.waiting, .chunk):
                held.phase = .delivered
                return held.reply
            case (.waiting, .terminal), (.waiting, .failure):
                held.phase = .finished
                return held.reply
            case (.delivered, .chunk):
                held.following = held.following ?? .failure(JSONRPCError(.unexpected(.chunk)))
                return nil
            case (.delivered, .terminal), (.delivered, .failure):
                held.following = held.following ?? frame
                return nil
            case (.finished, _): return nil
            }
        }
        reply?.resolve(frame)
    }

    func next(acknowledging previous: Bool) -> (reply: Deferred<StreamReply>, acknowledging: Bool) {
        let (reply, terminal, acknowledging) = state.withLock { held -> (Deferred<StreamReply>, StreamReply?, Bool) in
            switch held.phase {
            case .delivered where previous:
                let terminal = held.following.take()
                held.reply = Deferred()
                held.phase = terminal == nil ? .waiting : .finished
                return (held.reply, terminal, terminal == nil)
            case .waiting, .delivered, .finished: return (held.reply, nil, false)
            }
        }
        switch terminal {
        case let ready?: reply.resolve(ready)
        case nil: ()
        }
        return (reply, acknowledging)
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
            case first
            case following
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
                    held = .first
                    return self
                case .first, .following, .reading, .finished: return nil
                }
            }
        }

        func next() async throws(Failure) -> [Item]? {
            let position = phase.withLock { held in
                switch held {
                case .first, .following: exchange(&held, with: .reading)
                case .unclaimed, .reading, .finished: held
                }
            }
            switch position {
            case .first, .following:
                do throws(Failure) {
                    let value = try await read(position == .following)
                    return phase.withLock { held in
                        switch held {
                        case .reading:
                            held = value == nil ? .finished : .following
                            return value
                        case .unclaimed, .first, .following, .finished: return nil
                        }
                    }
                } catch {
                    finish()
                    throw error
                }
            case .unclaimed, .reading, .finished: return nil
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
