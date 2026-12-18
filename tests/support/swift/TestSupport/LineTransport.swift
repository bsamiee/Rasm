package import Foundation
internal import System

// --- [MODELS] --------------------------------------------------------------------------

package struct LineTransport: Sendable {
    package let lines: AsyncThrowingStream<Data, any Error>
    package let input: AsyncThrowingStream<Data, any Error>.Continuation
    package let written: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation

    package init() {
        (lines, input) = AsyncThrowingStream.makeStream()
        (written, output) = AsyncStream.makeStream()
    }

    package func write(_ line: Data) async throws {
        try Task.checkCancellation()
        return switch output.yield(line) {
        case .enqueued: ()
        case .terminated: throw Errno.brokenPipe
        case .dropped: throw Errno.noBufferSpace
        @unknown default: throw Errno.ioError
        }
    }

    package func finishWriting() { output.finish() }
}
