package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct LineTransport<Message: Decodable & Sendable>: Sendable {
    package let lines: AsyncThrowingStream<Data, any Error>
    package let input: AsyncThrowingStream<Data, any Error>.Continuation
    package let messages: AsyncStream<Message>
    private let output: AsyncStream<Message>.Continuation

    package init(of _: Message.Type) {
        (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        (messages, output) = AsyncStream<Message>.makeStream()
    }

    package func write(_ line: Data) throws(any Error) { output.yield(try JSONDecoder().decode(Message.self, from: line)) }

    package func finishWriting() { output.finish() }
}
