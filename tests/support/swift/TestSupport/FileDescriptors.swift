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
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe mkfifo(path, S_IRUSR | S_IWUSR) } }
        let opened = try FileDescriptor.open(path, mode, options: [.nonBlocking, .closeOnExec])
        self.path = path
        end = OwnedFileDescriptor(opened)
    }

    package var descriptor: FileDescriptor { end.descriptor }

    package func send(_ line: String = "", sourceLocation: SourceLocation = #Testing::sourceLocation) {
        do { _ = try descriptor.writeAll("\(line)\n".utf8) } catch { Issue.record(error, "Writing to \(path)", sourceLocation: sourceLocation) }
    }

    private func read(upTo size: Int) async throws -> Data? {
        var chunk = Data(count: size)
        do {
            chunk.count = try unsafe chunk.withUnsafeMutableBytes { buffer in try unsafe descriptor.read(into: buffer) }
            return chunk.isEmpty ? nil : chunk
        } catch Errno.wouldBlock { return try await descriptor.chunks(ofSize: size).first { _ in true } }
    }

    package func line(within limit: Duration) async throws -> String? {
        try Task.checkCancellation()
        switch try unread.withLock({ bytes in try LinePeer.next(in: &bytes, atEnd: false) }) {
        case let line?: return line
        case nil:
            let atEnd = try await Task.withDeadline(in: limit) { [self] in
                let size = max(1, try descriptor.stat().preferredIOBlockSize)
                while let chunk = try await read(upTo: size) {
                    unread.withLock { bytes in bytes.append(chunk) }
                    try Task.checkCancellation()
                    switch chunk.firstIndex(of: UInt8(ascii: "\n")) {
                    case .some: return false
                    case nil: break
                    }
                }
                try Task.checkCancellation()
                return true
            }
            return try atEnd.flatMap { ended in try unread.withLock { bytes in try LinePeer.next(in: &bytes, atEnd: ended) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ExitTest {
    package func withFileDescriptorLimit<Value>(allowingPipes count: Int, sourceLocation: SourceLocation = #Testing::sourceLocation, _ body: () async throws -> Value) async throws -> Value {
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
        return try await Swift.Result(catching: body).get(sourceLocation: sourceLocation) {
            try ProcessInstance.setOpenFileLimit(original)
            #expect(try capacity(for: count) == limited.rlim_cur, sourceLocation: sourceLocation)
        }
    }
}
