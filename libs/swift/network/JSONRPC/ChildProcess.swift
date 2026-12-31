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
        try JSONRPCError.require((configuration.platformOptions.processGroupID ?? 0) >= 0, .system(.invalidArgument))
        try await JSONRPCError.catching {
            let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
            let input = OwnedFileDescriptor(reading)
            let output = try StreamOutput(OwnedFileDescriptor(writing))
            defer { await output.close() }
            let child = try await configuration.session(input: input, exitGrace: exitGrace, diagnostics: diagnostics) { identifier, messages in
                let exchange = await Result { () async throws(JSONRPCError) in try await peer.run(from: messages, to: output, processIdentifier: identifier) }
                await output.close()
                return exchange
            }
            let failure: JSONRPCError? =
                switch (child.value, child.status.isSuccess) {
                case (.success, true): nil
                case (.success, false), (.failure(.closed), false), (.failure(.system(.brokenPipe)), false), (.failure(.system(.connectionReset)), false):
                    .exited(child.status, standardError: child.diagnostics.tail)
                case (.failure(let failure), _): failure
                }
            let failures: [JSONRPCError] = child.failures.map { failure in JSONRPCError(failure) } + child.diagnostics.failures
            let distinct = failures.reduce(into: [failure].compactMap(\.self)) { known, failure in known += known.contains { $0.reason == failure.reason } ? [] : [failure] }
            try JSONRPCError(distinct)?.raise()
        }
        try JSONRPCError.checkCancellation()
    }

    @Sendable private func diagnostics(from chunks: ThrowingStream<Data, Errno>) async -> (tail: String, failures: [JSONRPCError]) {
        let processor = NIOSingleStepByteToMessageProcessor(LineDecoder(limit: errorLimit))
        var tail = CircularBuffer<UInt8>()
        func receive(_ line: ByteBuffer) {
            let bytes = line.readableBytesView
            tail.append(contentsOf: bytes.suffix(errorLimit))
            tail.removeFirst(max(0, tail.count - errorLimit))
            report(String(decoding: bytes.last == UInt8(ascii: "\n") ? bytes.dropLast() : bytes, as: UTF8.self))
        }
        var failures: [JSONRPCError] = []
        do {
            var chunks = chunks.makeAsyncIterator()
            while let bytes = try await chunks.next(isolation: nil) { try processor.process(buffer: ByteBuffer(data: bytes), receive) }
        } catch { failures.append(JSONRPCError(error)) }
        do { try processor.finishProcessing(seenEOF: true, receive) } catch { failures.append(JSONRPCError(error)) }
        return (String(decoding: tail.drop(while: UTF8.isContinuation), as: UTF8.self), failures)
    }
}

private struct LineDecoder: NIOSingleStepByteToMessageDecoder {
    private static let scalarWidth = 4

    let limit: Int

    func decode(buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let bytes = buffer.readableBytesView
        let (newline, boundaries) = (UInt8(ascii: "\n"), (bytes.startIndex..<bytes.endIndex).dropFirst())
        func startsScalar(_ index: Int) -> Bool { !UTF8.isContinuation(bytes[index]) }
        let segment: Int? = bytes.count > limit ? boundaries.prefix(limit).last(where: startsScalar) ?? boundaries.dropFirst(limit).first(where: startsScalar) : nil
        let end: Int? = (bytes.prefix(limit).firstIndex(of: newline) ?? segment).map { index in bytes[index] == newline ? index + 1 : index }
        let whole: Int? = bytes.count > limit && bytes.count >= Self.scalarWidth ? bytes.endIndex : nil
        return (end ?? whole).flatMap { end in buffer.readSlice(length: end - bytes.startIndex) }
    }

    func decodeLast(buffer: inout ByteBuffer, seenEOF _: Bool) throws(JSONRPCError) -> ByteBuffer? {
        try decode(buffer: &buffer) ?? (buffer.readableBytes > 0 ? buffer.readSlice(length: buffer.readableBytes) : nil)
    }
}
