internal import Concurrency
internal import Darwin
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
        @Sendable func diagnostics(from chunks: ThrowingStream<Data, Errno>) async -> (tail: String, failures: [JSONRPCError]) {
            let processor = NIOSingleStepByteToMessageProcessor(FrameDecoder(diagnostics: limit))
            var tail = CircularBuffer<UInt8>()
            func receive(_ line: ByteBuffer) {
                let bytes = line.readableBytesView
                report(String(decoding: bytes.last == UInt8(ascii: "\n") ? bytes.dropLast() : bytes, as: UTF8.self))
            }
            let read = await Result { () async throws(any Error) in
                var input = chunks.makeAsyncIterator()
                while let chunk = try await input.next(isolation: nil) {
                    let suffix = chunk.suffix(limit)
                    tail.removeFirst(max(0, tail.count - (limit - suffix.count)))
                    tail.append(contentsOf: suffix)
                    try processor.process(buffer: ByteBuffer(data: chunk), receive)
                }
            }
            let finish = Result { () throws(any Error) in try processor.finishProcessing(seenEOF: true, receive) }
            let failures = [read.failure, finish.failure].compactMap { $0.map { JSONRPCError($0) } }
            return (String(decoding: tail.drop(while: UTF8.isContinuation), as: UTF8.self), failures)
        }
        return Self { peer async throws(JSONRPCError) in
            try await JSONRPCError.catching {
                try configuration.admit()
                let ends = try FileDescriptor.pipe(options: [.closeOnExec, .closeOnFork])
                let input = OwnedFileDescriptor(ends.readEnd)
                let writer = OwnedFileDescriptor(ends.writeEnd)
                _ = try fileCall(retryingInterrupts: true) { fcntl(ends.readEnd.rawValue, F_SETFD, FD_CLOEXEC) }
                let output = try StreamOutput(writer)
                do {
                    let child = try await configuration.session(input: input, closingInput: output.close, exitGrace: exitGrace, diagnostics: diagnostics) { identifier, chunks in
                        await output.run(peer, reading: chunks, processIdentifier: identifier)
                    }
                    let failure: JSONRPCError? =
                        switch child.value {
                        case .failure(.cancelled)? where Task.isCancelled: nil
                        case .success?, .failure(.closed)?, .failure(.system(.brokenPipe))?, .failure(.system(.connectionReset))?:
                            child.status.isSuccess ? child.value?.failure : .exited(child.status, standardError: child.diagnostics.tail)
                        case .failure?, nil: child.value?.failure
                        }
                    try JSONRPCError([failure, output.failure] + child.failures.map { JSONRPCError($0) } + child.diagnostics.failures)?.raise()
                } catch let error as ProcessError { throw JSONRPCError(error).adding([output.failure]) }
            }
            try JSONRPCError.checkCancellation()
        }
    }
}
