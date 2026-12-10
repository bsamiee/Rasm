internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Errors
internal import Foundation
internal import RPC
internal import System
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

private enum SocketRequest: Decodable, Sendable {
    case ping(value: String)
    case add(left: Int, right: Int)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func makeUnixAddress(at path: FilePath) throws -> sockaddr_un {
    var address = sockaddr_un()
    let maxBytes = MemoryLayout.size(ofValue: address.sun_path)
    let pathBytes = Array(path.string.utf8)
    guard pathBytes.count < maxBytes else { throw Errno.fileNameTooLong }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { target in
        unsafe target.copyBytes(from: pathBytes)
    }
    return address
}

private func connectUnixSocket(at path: FilePath) throws -> FileDescriptor {
    let address = try makeUnixAddress(at: path)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Errno(rawValue: errno) }
    var noSigPipe: Int32 = 1
    _ = unsafe Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    let connected: Int32 = withUnsafeBytes(of: address) { bytes in
        unsafe bytes.withMemoryRebound(to: sockaddr.self) { sockAddr in
            unsafe Darwin.connect(fd, sockAddr.baseAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        let code = Errno(rawValue: errno)
        _ = Darwin.close(fd)
        throw code
    }
    return FileDescriptor(rawValue: fd)
}

private func connectWhenReady(at path: FilePath) async throws -> FileDescriptor {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        do {
            return try connectUnixSocket(at: path)
        } catch Errno.noSuchFileOrDirectory, Errno.connectionRefused {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    throw Errno.timedOut
}

private func readLine(from fd: FileDescriptor) throws -> Data {
    var collected = Data()
    var byte: UInt8 = 0
    while true {
        let count = unsafe Darwin.read(fd.rawValue, &byte, 1)
        if count == 0 { break }
        guard count > 0 else { throw Errno(rawValue: errno) }
        if byte == UInt8(ascii: "\n") { break }
        collected.append(byte)
    }
    return collected
}

private func writeAll(_ data: Data, to fd: FileDescriptor) throws {
    try unsafe data.withUnsafeBytes { bytes in
        var sent = 0
        while sent < bytes.count {
            let chunk = unsafe Darwin.write(fd.rawValue, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
            guard chunk > 0 else { throw Errno(rawValue: errno) }
            sent += chunk
        }
    }
}

private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = URL(filePath: "/tmp/rpc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    try await body(directory)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct UnixSocketServerTests {
    @Test
    func acceptsSameUIDClientWithMode0600AndUnlinksOnCancel() async throws {
        try await withTemporaryDirectory { directory in
            let socketPath = FilePath(directory.appending(component: "rpc.sock").path(percentEncoded: false))
            let server = Task {
                try await UnixSocketServer.serve(at: socketPath) { (request: SocketRequest) in
                    switch request {
                        case .ping(let value): .value(value)
                        case .add(let left, let right): .value(left + right)
                    }
                }
            }
            defer { server.cancel() }
            let client = try await connectWhenReady(at: socketPath)
            defer { _ = Darwin.close(client.rawValue) }

            var info = stat()
            let statResult = unsafe socketPath.withPlatformString { path in unsafe Darwin.lstat(path, &info) }
            expectNoDifference(statResult, 0)
            expectNoDifference(info.st_mode & 0o777, 0o600)
            let request = #"{"jsonrpc":"2.0","id":1,"method":"add","params":{"left":19,"right":23}}"# + "\n"
            try writeAll(Data(request.utf8), to: client)
            let line = try readLine(from: client)
            let reply = try JSONDecoder().decode(JSONValue.self, from: line)
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(1), "result": .integer(42)]))

            server.cancel()
            try await server.value
            let afterCancel = unsafe socketPath.withPlatformString { path in unsafe Darwin.lstat(path, &info) }
            expectNoDifference(afterCancel, -1)
            expectNoDifference(errno, ENOENT)
        }
    }

    @Test
    func refusesPeersOutsideTheConfiguredUID() async throws {
        try await withTemporaryDirectory { directory in
            let socketPath = FilePath(directory.appending(component: "restricted.sock").path(percentEncoded: false))
            let (dropped, drop) = AsyncStream<RPCError>.makeStream()
            let server = Task {
                try await UnixSocketServer.serve(at: socketPath, allowedUID: Darwin.geteuid() &+ 1, onDrop: { error in drop.yield(error) }) { (_: SocketRequest) in
                    Issue.record("Unauthorized peer reached the request handler")
                    return .value(nil)
                }
            }
            defer {
                server.cancel()
                drop.finish()
            }
            let client = try await connectWhenReady(at: socketPath)
            defer { _ = Darwin.close(client.rawValue) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            let configured = unsafe Darwin.setsockopt(client.rawValue, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            try #require(configured == 0)
            var drops = dropped.makeAsyncIterator()
            let failure = try #require(await drops.next(isolation: nil))
            let error = try #require(failure.reason[case: \.transport])
            expectNoDifference(error.domain, NSPOSIXErrorDomain)
            expectNoDifference(error.code, Int(Errno.permissionDenied.rawValue))
            expectNoDifference(try readLine(from: client), Data())
            server.cancel()
            try await server.value
        }
    }

    @Test
    func dropsLineOverflowErrorAndClosesConnectionWhenLineExceedsMaxBytes() async throws {
        try await withTemporaryDirectory { directory in
            let socketPath = FilePath(directory.appending(component: "overflow.sock").path(percentEncoded: false))
            let (dropped, drop) = AsyncStream<RPCError>.makeStream()
            let server = Task {
                try await UnixSocketServer.serve(at: socketPath, maxLineBytes: 32, onDrop: { error in drop.yield(error) }) { (request: SocketRequest) in
                    switch request {
                        case .ping(let value): .value(value)
                        case .add(let left, let right): .value(left + right)
                    }
                }
            }
            defer {
                server.cancel()
                drop.finish()
            }
            let client = try await connectWhenReady(at: socketPath)
            defer { _ = Darwin.close(client.rawValue) }
            let oversized = String(repeating: "x", count: 64) + "\n"
            try writeAll(Data(oversized.utf8), to: client)
            var drops = dropped.makeAsyncIterator()
            let error = try #require(await drops.next(isolation: nil))
            #expect(error.reason.is(\.decodingFailed))
            let underlying = try #require(error.reason[case: \.decodingFailed])
            expectNoDifference(underlying.domain, String(reflecting: LineOverflowError.self))
            expectNoDifference(try readLine(from: client), Data())
        }
    }

    @Test
    func refusesSymlinkAtSocketPathWithoutUnlinkingTarget() async throws {
        try await withTemporaryDirectory { directory in
            let targetURL = directory.appending(component: "target.txt")
            try Data("keep".utf8).write(to: targetURL)
            let linkURL = directory.appending(component: "link.sock")
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
            let socketPath = FilePath(linkURL.path(percentEncoded: false))

            let error = try await #require(throws: RPCError.self) {
                try await UnixSocketServer.serve(at: socketPath) { (_: SocketRequest) in .value(nil) }
            }
            #expect(error.reason.is(\.transport))
            #expect(FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)))
            #expect(try String(contentsOf: targetURL, encoding: .utf8) == "keep")
        }
    }

    @Test
    func replacesStaleSocketAndRefusesActiveSocket() async throws {
        try await withTemporaryDirectory { directory in
            let socketURL = directory.appending(component: "stale.sock")
            let socketPath = FilePath(socketURL.path(percentEncoded: false))

            let staleFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            #expect(staleFD >= 0)
            let address = try makeUnixAddress(at: socketPath)
            let bound: Int32 = withUnsafeBytes(of: address) { bytes in
                unsafe bytes.withMemoryRebound(to: sockaddr.self) { sockAddr in
                    unsafe Darwin.bind(staleFD, sockAddr.baseAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            expectNoDifference(bound, 0)
            _ = Darwin.close(staleFD)

            let active = Task {
                try await UnixSocketServer.serve(at: socketPath) { (_: SocketRequest) in .value("ok") }
            }
            defer { active.cancel() }
            let client = try await connectWhenReady(at: socketPath)
            defer { _ = Darwin.close(client.rawValue) }

            let conflict = try await #require(throws: RPCError.self) {
                try await UnixSocketServer.serve(at: socketPath) { (_: SocketRequest) in .value("conflict") }
            }
            #expect(conflict.reason.is(\.transport))
            try writeAll(Data((#"{"jsonrpc":"2.0","id":2,"method":"ping","params":{"value":"hi"}}"# + "\n").utf8), to: client)
            let reply = try JSONDecoder().decode(JSONValue.self, from: readLine(from: client))
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(2), "result": .string("ok")]))
        }
    }
}
