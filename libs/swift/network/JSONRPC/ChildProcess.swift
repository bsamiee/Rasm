internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import NIOCore
internal import NIOFoundationEssentialsCompat
internal import Processes
public import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Transport {
    public static func process(
        _ configuration: Configuration, exitGrace: Duration = .seconds(5), errorLimit: Int = 4 << 10, standardError report: @escaping @Sendable (_ line: String) -> Void = { _ in }
    ) -> Self {
        let limit = max(1, errorLimit)
        @Sendable func diagnostics(from chunks: ThrowingStream<Data, Errno>) async -> (tail: String, failures: [JSONRPCError?]) {
            let processor = NIOSingleStepByteToMessageProcessor(FrameDecoder(diagnostics: limit))
            var tail = CircularBuffer<UInt8>()
            func receive(_ line: ByteBuffer) {
                let bytes = line.readableBytesView
                let suffix = bytes.suffix(limit)
                tail.removeFirst(max(0, tail.count - (limit - suffix.count)))
                tail.append(contentsOf: suffix)
                report(String(decoding: bytes.last == UInt8(ascii: "\n") ? bytes.dropLast() : bytes, as: UTF8.self))
            }
            let read = await JSONRPCError.failure { () async throws(JSONRPCError) in
                try await chunks.results().forEach { chunk async throws(JSONRPCError) in try JSONRPCError.catching { try processor.process(buffer: ByteBuffer(data: chunk.get()), receive) } }
            }
            let finish = JSONRPCError.failure { () throws(JSONRPCError) in try JSONRPCError.catching { try processor.finishProcessing(seenEOF: true, receive) } }
            return (String(decoding: tail.drop(while: UTF8.isContinuation), as: UTF8.self), [read, finish])
        }
        return Self { peer async throws(JSONRPCError) in
            try await JSONRPCError.catching {
                try configuration.admit()
                let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
                let input = OwnedFileDescriptor(reading)
                let output = try StreamOutput(OwnedFileDescriptor(writing))
                let child = try await configuration.session(input: input, closingInput: output.close, exitGrace: exitGrace, diagnostics: diagnostics) { identifier, messages in
                    await Result { () async throws(JSONRPCError) in try await peer.run(from: messages.map(ByteBuffer.init(data:)), processIdentifier: identifier, write: output.write) }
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
    }
}
