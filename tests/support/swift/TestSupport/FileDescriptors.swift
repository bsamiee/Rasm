internal import Concurrency
internal import Darwin
internal import Encoding
package import Files
internal import Foundation
internal import Processes
internal import Synchronization
package import System
package import Testing

// --- [TYPES] ---------------------------------------------------------------------------

package final class OwnedPipe: Sendable {
    package let reader: FileDescriptor
    package let writer: FileDescriptor
    private let readEnd: Mutex<OwnedFileDescriptor?>
    private let writeEnd: Mutex<OwnedFileDescriptor?>

    package init() throws(Errno) {
        let pair = try FileDescriptor.pipe(options: .closeOnExec)
        let readEnd = OwnedFileDescriptor(pair.readEnd)
        let writeEnd = OwnedFileDescriptor(pair.writeEnd)
        try pair.writeEnd.suppressBrokenPipeSignal()
        (reader, writer) = (pair.readEnd, pair.writeEnd)
        self.readEnd = Mutex(readEnd)
        self.writeEnd = Mutex(writeEnd)
    }

    package func takeReader() throws(Errno) -> OwnedFileDescriptor { try Errno.require(readEnd.withLock { $0.take() }, or: .badFileDescriptor) }

    package func send(_ text: String) throws { _ = try writer.writeAll(text.utf8) }

    package func closeWriter() throws(Errno) { try writeEnd.withLock { held in held.take() }?.close() }

    package func close() {
        _ = readEnd.withLock { held in held.take() }
        _ = writeEnd.withLock { held in held.take() }
    }
}

package final class NamedPipe: Sendable {
    package let path: FilePath
    private let end: OwnedFileDescriptor
    private let unread = Mutex(Data())

    package init(_ name: String, _ mode: FileDescriptor.AccessMode = .readWrite) throws {
        let path = try TemporaryFolder.current.path.appending(name)
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe mkfifo(path, FilePermissions.ownerReadWrite.rawValue) } }
        let opened = try FileDescriptor.open(path, mode, options: [.nonBlocking, .closeOnExec])
        self.path = path
        end = OwnedFileDescriptor(opened)
    }

    package var descriptor: FileDescriptor { end.descriptor }

    package func send(_ line: String = "", sourceLocation: SourceLocation = #Testing::sourceLocation) {
        do { _ = try descriptor.writeAll("\(line)\n".utf8) } catch { Issue.record(error, "Writing to \(path)", sourceLocation: sourceLocation) }
    }

    package func line(within limit: Duration = .seconds(5)) async throws -> String? {
        try Task.checkCancellation()
        switch try unread.withLock({ bytes in try LinePeer.next(in: &bytes, atEnd: false) }) {
        case let line?: return line
        case nil:
            let atEnd = try await Task.withDeadline(in: limit) { [self] in
                let complete = try await descriptor.chunks().contains { chunk in
                    unread.withLock { bytes in bytes.append(chunk) }
                    try Task.checkCancellation()
                    return chunk.contains(UInt8(ascii: "\n"))
                }
                try Task.checkCancellation()
                return !complete
            }
            return try atEnd.flatMap { ended in try unread.withLock { bytes in try LinePeer.next(in: &bytes, atEnd: ended) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ExitTest {
    package func withFileDescriptorLimit<Value>(allowingPipes count: Int, sourceLocation: SourceLocation = #Testing::sourceLocation, _ body: () async throws -> Value) async throws -> Value {
        func capacity() throws(Errno) -> rlim_t {
            let pipes = try (0..<max(1, count)).map { _ throws(Errno) in try OwnedPipe() }
            defer { pipes.forEach { $0.close() } }
            let last = pipes[pipes.endIndex - 1]
            let (reader, writer) = (last.reader.rawValue, last.writer.rawValue)
            return count > 0 ? rlim_t(max(reader, writer)) + 1 : rlim_t(min(reader, writer))
        }

        let original = try ProcessInstance.openFileLimit()
        var limited = original
        limited.rlim_cur = try capacity()
        try ProcessInstance.setOpenFileLimit(limited)
        return try await Swift.Result(catching: body).get(sourceLocation: sourceLocation) {
            try ProcessInstance.setOpenFileLimit(original)
            #expect(try capacity() == limited.rlim_cur, sourceLocation: sourceLocation)
        }
    }
}
