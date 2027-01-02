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
                    let child = try await configuration.exchange(input: input, closingInput: output.close, exitGrace: exitGrace, diagnostics: diagnostics) { identifier, chunks in
                        await output.run(peer, reading: chunks, processIdentifier: identifier)
                    }
                    try JSONRPCError.childFailure(
                        child.value, status: child.status, diagnostics: child.diagnostics, handoff: child.handoff.map { JSONRPCError($0) }, writer: output.failure,
                        cleanup: child.cleanup.map { JSONRPCError($0) }, outer: child.outer.map { JSONRPCError($0) })?.raise()
                } catch let error as ProcessError { throw JSONRPCError(error).adding([output.failure]) }
            }
            try JSONRPCError.checkCancellation()
        }
    }
}

extension JSONRPCError {
    static func childFailure(
        _ exchange: Result<Void, Self>?, status: TerminationStatus?, diagnostics: (tail: String, failures: [Self]), handoff: [Self], writer: Self?, cleanup: [Self], outer: Self?
    ) -> Self? {
        let primary: Self? =
            switch exchange {
            case .success?, .failure(.closed)?, .failure(.system(.brokenPipe))?, .failure(.system(.connectionReset))?:
                status.flatMap { $0.isSuccess ? nil : Self.exited($0, standardError: diagnostics.tail) } ?? exchange?.failure
            case .failure?, nil: exchange?.failure
            }
        let exchangeFailures: [Self?] = [primary] + handoff + [writer]
        return Self(exchangeFailures + cleanup + diagnostics.failures + [outer])
    }
}
