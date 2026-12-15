public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct LineTransport<Message: Decodable & Sendable>: Sendable {
    public let lines: AsyncThrowingStream<Data, any Error>
    public let input: AsyncThrowingStream<Data, any Error>.Continuation
    public let messages: AsyncStream<Message>
    private let output: AsyncStream<Message>.Continuation

    public init(of _: Message.Type) {
        (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        (messages, output) = AsyncStream<Message>.makeStream()
    }

    public func write(_ line: Data) throws(any Error) { output.yield(try JSONDecoder().decode(Message.self, from: line)) }

    public func finishWriting() { output.finish() }
}
