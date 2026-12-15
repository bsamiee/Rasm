internal import Darwin
package import Foundation
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum UnixSocket: Sendable {
    package static func withClient(
        at path: FilePath, receiveTimeout: Duration = .seconds(5), serving serve: @escaping @Sendable (@escaping @Sendable () -> Void) async throws(any Error) -> Void,
        client body: (FileDescriptor) async throws(any Error) -> Void
    ) async throws(any Error) {
        try await withThrowingTaskGroup(of: Void.self) { servers in
            let (readiness, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
            servers.addTask {
                defer { signal.finish() }
                try await serve { signal.yield() }
            }
            let outcome = await Result { () async throws(any Error) in
                var ready = readiness.makeAsyncIterator()
                let client: FileDescriptor =
                    switch await ready.next(isolation: nil) {
                    case .some: try unsafe open(at: path, receiveTimeout: receiveTimeout) { socket, address, length in unsafe Darwin.connect(socket, address, length) }
                    case nil: throw Errno.socketNotConnected
                    }
                defer { _ = Darwin.close(client.rawValue) }
                try await body(client)
            }
            servers.cancelAll()
            try await servers.waitForAll()
            try outcome.get()
        }
    }

    package static func bind(to path: FilePath) throws(Errno) -> FileDescriptor { try unsafe open(at: path) { socket, address, length in unsafe Darwin.bind(socket, address, length) } }

    private static func open(at path: FilePath, receiveTimeout: Duration = .zero, _ attach: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws(Errno) -> FileDescriptor {
        var address = sockaddr_un()
        let name = path.string.utf8
        let nameCapacity = MemoryLayout.size(ofValue: address.sun_path)
        let pathBytes =
            switch name.count {
            case ..<nameCapacity: Array(name)
            default: throw Errno.fileNameTooLong
            }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in unsafe target.copyBytes(from: pathBytes) }

        let socket =
            switch Darwin.socket(AF_UNIX, SOCK_STREAM, 0) {
            case let descriptor where descriptor >= 0: descriptor
            default: throw Errno(rawValue: errno)
            }
        let (seconds, attoseconds) = receiveTimeout.components
        var timeout = timeval(tv_sec: Int(seconds), tv_usec: Int32(attoseconds / 1_000_000_000_000))
        var ignoresBrokenPipe: Int32 = 1
        let status =
            switch unsafe Darwin.setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &ignoresBrokenPipe, socklen_t(MemoryLayout<Int32>.size)) {
            case 0:
                switch unsafe Darwin.setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) {
                case 0:
                    withUnsafePointer(to: address) { pointer in
                        unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in unsafe attach(socket, target, socklen_t(MemoryLayout<sockaddr_un>.size)) }
                    }
                case let failure: failure
                }
            case let failure: failure
            }
        switch status {
        case 0: return FileDescriptor(rawValue: socket)
        default:
            let error = Errno(rawValue: errno)
            _ = Darwin.close(socket)
            throw error
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    package func readLine() throws(any Error) -> Data {
        let receive = { () -> Result<UInt8?, any Error> in
            Result {
                var byte: UInt8 = 0
                let count = try withUnsafeMutableBytes(of: &byte) { target in try unsafe read(into: target) }
                return count == 1 ? byte : nil
            }
        }
        let bytes = sequence(first: receive()) { last in
            switch last {
            case .success(let byte?) where byte != UInt8(ascii: "\n"): receive()
            case .success, .failure: nil
            }
        }
        return Data(try bytes.compactMap { try $0.get() })
    }
}
