internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import NIOCore
internal import NIOFoundationEssentialsCompat
internal import Processes
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct ChildProcess: Sendable {
    let configuration: Configuration
    let exitGrace: Duration
    let errorLimit: Int
    let report: @Sendable (String) -> Void

    func run(_ peer: Peer) async throws(JSONRPCError) {
        try await JSONRPCError.catching {
            try configuration.admit()
            let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
            let input = OwnedFileDescriptor(reading)
            let output = try StreamOutput(OwnedFileDescriptor(writing))
            let child = try await configuration.session(input: input, closingInput: output.close, exitGrace: exitGrace, diagnostics: diagnostics) { identifier, messages in
                await Result { () async throws(JSONRPCError) in try await peer.run(from: messages, to: output, processIdentifier: identifier) }
            }
            let failure: JSONRPCError? =
                switch (child.value, child.status.isSuccess) {
                case (nil, _), (.success?, true): nil
                case (.success?, false), (.failure(.closed)?, false), (.failure(.system(.brokenPipe))?, false), (.failure(.system(.connectionReset))?, false):
                    .exited(child.status, standardError: child.diagnostics.tail)
                case (.failure(let failure)?, _): failure
                }
            try JSONRPCError([failure] + child.failures.map { JSONRPCError($0) } + child.diagnostics.failures)?.raise()
        }
        try JSONRPCError.checkCancellation()
    }

    @Sendable private func diagnostics(from chunks: ThrowingStream<Data, Errno>) async -> (tail: String, failures: [JSONRPCError?]) {
        let processor = NIOSingleStepByteToMessageProcessor(FrameDecoder(.lines, limit: errorLimit, diagnostics: true))
        var tail = CircularBuffer<UInt8>()
        func receive(_ line: ByteBuffer) {
            let bytes = line.readableBytesView
            let suffix = bytes.suffix(errorLimit)
            tail.removeFirst(max(0, tail.count - (errorLimit - suffix.count)))
            tail.append(contentsOf: suffix)
            report(String(decoding: bytes.last == UInt8(ascii: "\n") ? bytes.dropLast() : bytes, as: UTF8.self))
        }
        let read = await JSONRPCError.failure { () async throws(JSONRPCError) in
            try await chunks.results().forEach { chunk async throws(JSONRPCError) in try JSONRPCError.catching { try processor.process(buffer: ByteBuffer(data: chunk.get()), receive) } }
        }
        let finish = JSONRPCError.failure { () throws(JSONRPCError) in try JSONRPCError.catching { try processor.finishProcessing(seenEOF: true, receive) } }
        return (String(decoding: tail.drop(while: UTF8.isContinuation), as: UTF8.self), [read, finish])
    }
}
