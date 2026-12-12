internal import Concurrency
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

enum StreamReply: Sendable {
    case chunk(Data)
    case terminal(Data)
    case failure(DomainError<RPCReason>)
}

final class StreamInbox: Sendable {
    private enum Phase { case waiting, delivered, finished }

    private let state = Mutex<(reply: Deferred<StreamReply>, phase: Phase, following: StreamReply?)>((Deferred(), .waiting, nil))
    let subject: String

    init(subject: String) { self.subject = subject }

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
                held.following = held.following ?? .failure(Self.unexpected(subject))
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
            switch (previous, held.phase) {
            case (true, .delivered):
                let terminal = held.following.take()
                held.reply = Deferred()
                held.phase = terminal == nil ? .waiting : .finished
                return (held.reply, terminal, terminal == nil)
            case (_, _): return (held.reply, nil, false)
            }
        }
        _ = terminal.map { reply.resolve($0) }
        return (reply, acknowledging)
    }

    private static func unexpected(_ subject: String) -> DomainError<RPCReason> {
        let cause = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "RPC stream received another chunk before acknowledgement"))
        return DomainError(subject: subject, cause: cause, classifiedBy: RPCReason.decodingFailed)
    }
}

// --- [SEQUENCES] -----------------------------------------------------------------------

public struct RPCStream<Item: Decodable & Sendable, Failure: Error>: AsyncSequence, Sendable {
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
        private enum Phase { case unclaimed, first, following, reading, finished }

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

@available(*, unavailable) extension RPCStream.AsyncIterator: Sendable {}
