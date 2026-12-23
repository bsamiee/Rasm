internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import JSONRPC
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum SocketRequest: Decodable, Sendable {
    case ping(value: String)
    case add(left: Int, right: Int)

    var response: Server.Response {
        switch self {
        case .ping(let value): .value(value)
        case .add(let left, let right): .value(left + right)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.socketDirectory, .timeLimit(.minutes(1))) struct UnixSocketServerTests {
    @Test func acceptsSameUIDClientWithMode0600AndUnlinksOnCancel() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketPath = FilePath(directory.appending(component: "rpc.sock").path(percentEncoded: false))
        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(on: .socket(URL(filePath: socketPath.string)), onReady: ready) { (request: SocketRequest) in request.response }.run()
        } client: { client in
            var info = stat()
            let statResult = unsafe socketPath.withPlatformString { path in unsafe Darwin.lstat(path, &info) }
            expectNoDifference(statResult, 0)
            expectNoDifference(info.st_mode & 0o777, 0o600)
            let request = #"{"jsonrpc":"2.0","id":1,"method":"add","params":{"left":19,"right":23}}"# + "\n"
            try await client.write(Data(request.utf8))
            let line = try #require(try await client.readLine())
            #expect(line.last == UInt8(ascii: "\n"))
            let reply = try JSONDecoder().decode(JSONValue.self, from: line)
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(1), "result": .integer(42)]))
        }
        var info = stat()
        let (afterCancel, removalError) = unsafe socketPath.withPlatformString { path in
            let status = unsafe Darwin.lstat(path, &info)
            return (status, errno)
        }
        expectNoDifference(afterCancel, -1)
        expectNoDifference(removalError, ENOENT)
    }

    @Test func refusesPeersOutsideTheConfiguredUID() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketPath = FilePath(directory.appending(component: "restricted.sock").path(percentEncoded: false))
        let dropped = Mutex<[JSONRPCError]>([])
        try await UnixSocket.withClient(at: socketPath, timeout: .seconds(2)) { ready in
            try await Server(
                on: .socket(URL(filePath: socketPath.string)), configuration: .init(allowedUser: UserID(rawValue: Darwin.geteuid() &+ 1)), onReady: ready,
                onDrop: { error in dropped.withLock { $0.append(error) } },
                { (_: SocketRequest) in
                    Issue.record("Unauthorized peer reached the request handler")
                    return .value(nil)
                }
            ).run()
        } client: { client in
            let closed = try await client.readLine()
            expectNoDifference(closed, nil)
        }
        let failures = dropped.withLock { $0 }
        expectNoDifference(failures.map(\.reason[case: \.peer]), [UserID(rawValue: Darwin.geteuid())])
    }

    @Test func dropsLineOverflowAndClosesConnectionWhenLineExceedsMaxBytes() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketPath = FilePath(directory.appending(component: "overflow.sock").path(percentEncoded: false))
        let dropped = Mutex<[JSONRPCError]>([])
        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(
                on: .socket(URL(filePath: socketPath.string)), configuration: .init(maxLineBytes: 32), onReady: ready, onDrop: { error in dropped.withLock { $0.append(error) } },
                { (request: SocketRequest) in request.response }
            ).run()
        } client: { client in
            let oversized = String(repeating: "x", count: 64) + "\n"
            try await client.write(Data(oversized.utf8))
            let closed = try await client.readLine()
            expectNoDifference(closed, nil)
        }
        let failures = dropped.withLock { $0 }
        expectNoDifference(failures.map(\.reason[case: \.overflow]), [32])
    }

    @Test func refusesSymlinkAtSocketPathWithoutUnlinkingTarget() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let targetURL = directory.appending(component: "target.txt")
        try Data("keep".utf8).write(to: targetURL)
        let linkURL = directory.appending(component: "link.sock")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
        let socketPath = FilePath(linkURL.path(percentEncoded: false))

        let error = try await #require(throws: JSONRPCError.self) {
            try await UnixSocket.withClient(at: socketPath) { ready in
                try await Server(on: .socket(linkURL), onReady: ready) { (_: SocketRequest) in .value(nil) }.run()
            } client: { _ in
                Issue.record("Client ran after the server refused the socket path")
            }
        }
        let refused = try #require(error.reason[case: \.socket])
        #expect(refused.0 == linkURL)
        expectNoDifference(refused.1, .notSocket)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: socketPath.string) == targetURL.path(percentEncoded: false))
        #expect(try String(contentsOf: targetURL, encoding: .utf8) == "keep")
    }

    @Test func replacesStaleSocketAndRefusesActiveSocket() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketURL = directory.appending(component: "stale.sock")
        let socketPath = FilePath(socketURL.path(percentEncoded: false))

        try UnixSocket.bind(to: socketPath).close()

        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(on: .socket(socketURL), onReady: ready) { (_: SocketRequest) in .value("ok") }.run()
        } client: { client in
            let conflict = try await #require(throws: JSONRPCError.self) { try await Server(on: .socket(socketURL)) { (_: SocketRequest) in .value("conflict") }.run() }
            let refused = try #require(conflict.reason[case: \.socket])
            #expect(refused.0 == socketURL)
            expectNoDifference(refused.1, .addressInUse)
            try await client.write(Data((#"{"jsonrpc":"2.0","id":2,"method":"ping","params":{"value":"hi"}}"# + "\n").utf8))
            let reply = try JSONDecoder().decode(JSONValue.self, from: #require(try await client.readLine()))
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(2), "result": .string("ok")]))
        }
    }

    @Test func reportsClientFailureWhenServerTeardownAlsoFails() async throws {
        let socketURL = try #require(TemporaryDirectory.current).appending(component: "teardown.sock")
        let socketPath = FilePath(socketURL.path(percentEncoded: false))
        await #expect(throws: Errno.badMessage) {
            try await UnixSocket.withClient(at: socketPath) { ready in
                try await Server(on: .socket(socketURL), onReady: ready) { (_: SocketRequest) in .value(nil) }.run()
                throw Errno.ioError
            } client: { _ in
                throw Errno.badMessage
            }
        }
    }

    @Test func readsAReplyLargerThanOneSocketRead() async throws {
        let socketURL = try #require(TemporaryDirectory.current).appending(component: "echo.sock")
        let socketPath = FilePath(socketURL.path(percentEncoded: false))
        let value = String(repeating: "λ", count: Int(Darwin.getpagesize()))
        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(on: .socket(socketURL), onReady: ready) { (request: SocketRequest) in request.response }.run()
        } client: { client in
            let request = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"value":"\#(value)"}}"# + "\n"
            try await client.write(Data(request.utf8))
            let line = try #require(try await client.readLine())
            #expect(line.last == UInt8(ascii: "\n"))
            let reply = try JSONDecoder().decode(JSONValue.self, from: line)
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(1), "result": .string(value)]))
        }
    }

    @Test func timesOutWhenServerDoesNotSignalReadiness() async throws {
        let socketPath = FilePath(try #require(TemporaryDirectory.current).appending(component: "unready.sock").path(percentEncoded: false))
        let (wait, stop) = AsyncStream<Void>.makeStream()
        defer { stop.finish() }
        await #expect(throws: Errno.timedOut) {
            try await UnixSocket.withClient(at: socketPath, timeout: .milliseconds(50)) { _ in
                _ = await wait.first { _ in true }
            } client: { _ in
                Issue.record("Client ran before readiness")
            }
        }
    }
}
