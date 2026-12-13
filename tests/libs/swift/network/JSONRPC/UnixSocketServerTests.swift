internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import System
internal import TestSupport
internal import Testing
internal import TestingSupport

// --- [TYPES] ---------------------------------------------------------------------------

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
        var info = stat()
        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(on: .socket(URL(filePath: socketPath.string)), onReady: ready) { (request: SocketRequest) in request.response }.run()
        } client: { client in
            let statResult = unsafe socketPath.withPlatformString { path in unsafe Darwin.lstat(path, &info) }
            expectNoDifference(statResult, 0)
            expectNoDifference(info.st_mode & 0o777, 0o600)
            let request = #"{"jsonrpc":"2.0","id":1,"method":"add","params":{"left":19,"right":23}}"# + "\n"
            try client.writeAll(Data(request.utf8))
            let line = try client.readLine()
            expectNoDifference(line.last, UInt8(ascii: "\n"))
            let reply = try JSONDecoder().decode(JSONValue.self, from: line)
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(1), "result": .integer(42)]))
        }
        let afterCancel = unsafe socketPath.withPlatformString { path in unsafe Darwin.lstat(path, &info) }
        let removalError = errno
        expectNoDifference(afterCancel, -1)
        expectNoDifference(removalError, ENOENT)
    }

    @Test func refusesPeersOutsideTheConfiguredUID() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketPath = FilePath(directory.appending(component: "restricted.sock").path(percentEncoded: false))
        let (dropped, drop) = AsyncStream<JSONRPCError>.makeStream()
        defer { drop.finish() }
        try await UnixSocket.withClient(at: socketPath, receiveTimeout: .seconds(2)) { ready in
            try await Server(
                on: .socket(URL(filePath: socketPath.string)), configuration: .init(allowedUser: UserID(rawValue: Darwin.geteuid() &+ 1)), onReady: ready, onDrop: { error in drop.yield(error) },
                { (_: SocketRequest) in
                    Issue.record("Unauthorized peer reached the request handler")
                    return .value(nil)
                }
            ).run()
        } client: { client in
            var drops = dropped.makeAsyncIterator()
            let failure = try #require(await drops.next(isolation: nil))
            expectNoDifference(failure.reason[case: \.peer], UserID(rawValue: Darwin.geteuid()))
            expectNoDifference(try client.readLine(), Data())
        }
    }

    @Test func dropsLineOverflowAndClosesConnectionWhenLineExceedsMaxBytes() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketPath = FilePath(directory.appending(component: "overflow.sock").path(percentEncoded: false))
        let (dropped, drop) = AsyncStream<JSONRPCError>.makeStream()
        defer { drop.finish() }
        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(
                on: .socket(URL(filePath: socketPath.string)), configuration: .init(maxLineBytes: 32), onReady: ready, onDrop: { error in drop.yield(error) },
                { (request: SocketRequest) in request.response }
            ).run()
        } client: { client in
            let oversized = String(repeating: "x", count: 64) + "\n"
            try client.writeAll(Data(oversized.utf8))
            var drops = dropped.makeAsyncIterator()
            let error = try #require(await drops.next(isolation: nil))
            expectNoDifference(error.reason[case: \.overflow], 32)
            expectNoDifference(try client.readLine(), Data())
        }
    }

    @Test func refusesSymlinkAtSocketPathWithoutUnlinkingTarget() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let targetURL = directory.appending(component: "target.txt")
        try Data("keep".utf8).write(to: targetURL)
        let linkURL = directory.appending(component: "link.sock")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
        let socketPath = FilePath(linkURL.path(percentEncoded: false))

        let error = try await #require(throws: JSONRPCError.self) { try await Server(on: .socket(URL(filePath: socketPath.string))) { (_: SocketRequest) in .value(nil) }.run() }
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

        let stale = try UnixSocket.bind(to: socketPath)
        _ = Darwin.close(stale.rawValue)

        try await UnixSocket.withClient(at: socketPath) { ready in
            try await Server(on: .socket(socketURL), onReady: ready) { (_: SocketRequest) in .value("ok") }.run()
        } client: { client in
            let conflict = try await #require(throws: JSONRPCError.self) { try await Server(on: .socket(socketURL)) { (_: SocketRequest) in .value("conflict") }.run() }
            let refused = try #require(conflict.reason[case: \.socket])
            #expect(refused.0 == socketURL)
            expectNoDifference(refused.1, .addressInUse)
            try client.writeAll(Data((#"{"jsonrpc":"2.0","id":2,"method":"ping","params":{"value":"hi"}}"# + "\n").utf8))
            let reply = try JSONDecoder().decode(JSONValue.self, from: client.readLine())
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(2), "result": .string("ok")]))
        }
    }
}
