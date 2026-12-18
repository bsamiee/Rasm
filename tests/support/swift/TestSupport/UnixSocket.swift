internal import Darwin
internal import Dispatch
package import Files
package import Foundation
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum UnixSocket: Sendable {
    package struct Client: ~Copyable, Sendable {
        private let socket: OwnedFileDescriptor
        private static let delimiter = UInt8(ascii: "\n")
        private var unread = Data()

        fileprivate init(_ socket: consuming OwnedFileDescriptor) { self.socket = socket }

        package func write(_ bytes: Data) async throws {
            try Task.checkCancellation()
            let descriptor = socket.descriptor
            let outcome = await Self.perform { Result { _ = try descriptor.writeAll(bytes) } }
            try Task.checkCancellation()
            try outcome.get()
        }

        package mutating func readLine() async throws(Errno) -> Data? {
            guard !Task.isCancelled else { throw .canceled }
            if let newline = unread.firstIndex(of: Self.delimiter) {
                let end = unread.index(after: newline)
                let line = unread[..<end]
                unread = unread[end...]
                return line
            }
            let descriptor = socket.descriptor
            let pending = unread
            unread = Data()
            let (next, outcome) = await Self.perform { Self.readLine(from: descriptor, pending: pending) }
            guard !Task.isCancelled else { throw .canceled }
            unread = next
            return try outcome.get()
        }

        private static func perform<Value: Sendable>(_ operation: @escaping @Sendable () -> Value) async -> Value {
            await withCheckedContinuation { reply in DispatchQueue.global().async { reply.resume(returning: operation()) } }
        }

        private static func readLine(from descriptor: FileDescriptor, pending: Data) -> (Data, Result<Data?, Errno>) {
            var line = pending
            let chunks = sequence(state: ()) { _ -> Result<Data, Errno>? in
                Result { () throws(Errno) -> Data in
                    var bytes = Data(count: Int(Darwin.getpagesize()))
                    let count = try unsafe bytes.withUnsafeMutableBytes { buffer throws(Errno) in
                        try fileCall(retryingInterrupts: true) { unsafe Darwin.read(descriptor.rawValue, buffer.baseAddress, buffer.count) }
                    }
                    bytes.count = count
                    return bytes
                }
            }
            let end = chunks.lazy.compactMap { chunk -> (Data, Result<Data?, Errno>)? in
                switch chunk {
                case .failure(let error): return (line, .failure(error))
                case .success(let bytes) where bytes.isEmpty: return (Data(), line.isEmpty ? .success(nil) : .failure(.badMessage))
                case .success(let bytes):
                    switch bytes.firstIndex(of: delimiter) {
                    case let newline?:
                        line.append(bytes[...newline])
                        return (bytes.suffix(from: bytes.index(after: newline)), .success(line))
                    case nil:
                        line.append(bytes)
                        return nil
                    }
                }
            }.first { _ in true }
            return switch end {
            case let result?: result
            case nil: preconditionFailure("Socket reads end with a line, EOF, or an error")
            }
        }
    }

    private enum Completion: Sendable {
        case server
        case client
    }

    package static func withClient(
        at path: FilePath, timeout: Duration = .seconds(5), serving serve: @escaping @Sendable (@escaping @Sendable () -> Void) async throws -> Void,
        client body: @escaping @Sendable (inout Client) async throws -> Void
    ) async throws(any Error) {
        guard timeout >= .zero else { throw Errno.invalidArgument }
        try await withThrowingTaskGroup(of: Completion.self) { tasks in
            try Task.checkCancellation()
            let (readiness, signal) = AsyncThrowingStream<Void, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
            tasks.addTask {
                do {
                    try await serve { signal.yield() }
                    signal.finish(throwing: Errno.socketNotConnected)
                    return .server
                } catch {
                    signal.finish(throwing: error)
                    throw error
                }
            }
            tasks.addTask {
                do {
                    async let _ = { () async in
                        if timeout > .zero, (try? await Task.sleep(for: timeout)) != nil {
                            signal.finish(throwing: Errno.timedOut)
                        }
                    }()
                    var ready = readiness.makeAsyncIterator()
                    let started = try await ready.next(isolation: nil) != nil
                    try Task.checkCancellation()
                    guard started else { throw Errno.socketNotConnected }
                }
                let socket = try open(at: path, timeout: timeout) { descriptor, address, length in
                    unsafe Darwin.connect(descriptor, address, length)
                }
                let descriptor = socket.descriptor.rawValue
                var client = Client(socket)
                defer { withExtendedLifetime(client) {} }
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await body(&client)
                    try Task.checkCancellation()
                } onCancel: {
                    _ = Darwin.shutdown(descriptor, SHUT_RDWR)
                }
                return .client
            }
            switch try await tasks.next() {
            case .client:
                tasks.cancelAll()
                try await tasks.waitForAll()
            case .server: try await tasks.waitForAll()
            case nil: preconditionFailure("A socket fixture has a server and a client")
            }
        }
    }

    package static func bind(to path: FilePath) throws(Errno) -> OwnedFileDescriptor {
        try open(at: path) { descriptor, address, length in unsafe Darwin.bind(descriptor, address, length) }
    }

    private static func open(
        at path: FilePath, timeout: Duration = .zero, _ attach: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws(Errno) -> OwnedFileDescriptor {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let length = unsafe path.withPlatformString { name in
            let length = unsafe strlen(name)
            switch length {
            case ..<capacity:
                withUnsafeMutableBytes(of: &address.sun_path) { target in
                    unsafe target.copyBytes(from: UnsafeRawBufferPointer(start: name, count: length))
                }
            default: ()
            }
            return length
        }
        switch length {
        case 0: throw .invalidArgument
        case capacity...: throw .fileNameTooLong
        default: ()
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + length)

        let socket = OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { Darwin.socket(AF_UNIX, SOCK_STREAM, 0) }))
        let descriptor = socket.descriptor
        try descriptor.preventInheritance()
        _ = try fileCall { Darwin.fcntl(descriptor.rawValue, F_SETNOSIGPIPE, 1) }
        switch timeout {
        case .zero: ()
        default:
            let (seconds, attoseconds) = timeout.components
            let attosecondsPerMicrosecond = Duration.microseconds(1).components.attoseconds
            let microseconds = max(seconds == 0 ? 1 : 0, attoseconds / attosecondsPerMicrosecond)
            var interval = timeval(tv_sec: Int(seconds), tv_usec: Int32(microseconds))
            try [SO_RCVTIMEO, SO_SNDTIMEO].forEach { option throws(Errno) in
                _ = try fileCall { unsafe Darwin.setsockopt(descriptor.rawValue, SOL_SOCKET, option, &interval, socklen_t(MemoryLayout<timeval>.size)) }
            }
        }
        _ = try fileCall {
            withUnsafePointer(to: address) { pointer in
                unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in unsafe attach(descriptor.rawValue, target, socklen_t(address.sun_len)) }
            }
        }
        return socket
    }
}
