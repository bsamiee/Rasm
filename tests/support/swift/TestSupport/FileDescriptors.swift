internal import Concurrency
internal import Darwin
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

    package func takeReader() throws(Errno) -> OwnedFileDescriptor {
        switch readEnd.withLock({ held in held.take() }) {
        case let descriptor?: return descriptor
        case nil: throw .badFileDescriptor
        }
    }

    package func closeWriter() throws(Errno) { try writeEnd.withLock { held in held.take() }?.close() }

    package func send(_ text: String) throws { _ = try writer.writeAll(text.utf8) }

    package func close() {
        _ = readEnd.withLock { held in held.take() }
        _ = writeEnd.withLock { held in held.take() }
    }
}

package struct NamedPipe: ~Copyable, Sendable {
    package let path: FilePath
    private let end: OwnedFileDescriptor

    package init(_ name: String, _ mode: FileDescriptor.AccessMode = .readWrite) throws {
        let path = try TemporaryFolder.current.path.appending(name)
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe mkfifo(path, S_IRUSR | S_IWUSR) } }
        let opened = try FileDescriptor.open(path, mode, options: [.nonBlocking, .closeOnExec])
        self.path = path
        end = OwnedFileDescriptor(opened)
    }

    package var descriptor: FileDescriptor { end.descriptor }

    package func send(_ line: String = "") { _ = try? descriptor.writeAll("\(line)\n".utf8) }

    package func line(within limit: Duration) async throws -> String? {
        let chunks = descriptor.chunks()
        return try await Task.withDeadline(in: limit) {
            var received = Data()
            _ = try await chunks.first { chunk in
                received.append(chunk)
                return received.contains(UInt8(ascii: "\n"))
            }
            return String(decoding: received.prefix { byte in byte != UInt8(ascii: "\n") }, as: UTF8.self)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ExitTest {
    package func withFileDescriptorLimit<Value>(allowingPipes count: Int, _ body: () async throws -> Value) async throws -> Value {
        func capacity(for remaining: Int) throws(Errno) -> rlim_t {
            let pipe = try OwnedPipe()
            let limit =
                switch remaining {
                case ...0: rlim_t(min(pipe.reader.rawValue, pipe.writer.rawValue))
                case 1: rlim_t(max(pipe.reader.rawValue, pipe.writer.rawValue)) + 1
                default: try capacity(for: remaining - 1)
                }
            pipe.close()
            return limit
        }

        let original = try ProcessInstance.openFileLimit()
        var limited = original
        limited.rlim_cur = try capacity(for: count)
        try ProcessInstance.setOpenFileLimit(limited)
        return try await Swift.Result(catching: body).get {
            try ProcessInstance.setOpenFileLimit(original)
            #expect(try capacity(for: count) == limited.rlim_cur)
        }
    }
}
