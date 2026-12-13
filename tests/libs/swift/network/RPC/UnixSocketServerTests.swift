internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import RPC
internal import System
internal import Testing
internal import TestingSupport
internal import TestSupport

// --- [TYPES] ---------------------------------------------------------------------------

private enum SocketRequest: Decodable, Sendable {
    case ping(value: String)
    case add(left: Int, right: Int)

    var response: RPCServer.Response {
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
        try await UnixSocket.withClient(
            at: socketPath, serving: { ready in try await RPCServer(on: .socket(URL(filePath: socketPath.string)), onReady: ready) { (request: SocketRequest) in request.response }.run() }
        ) { client in
            let statResult = unsafe socketPath.withPlatformString { path in unsafe Darwin.lstat(path, &info) }
            expectNoDifference(statResult, 0)
            expectNoDifference(info.st_mode & 0o777, 0o600)
            let request = #"{"jsonrpc":"2.0","id":1,"method":"add","params":{"left":19,"right":23}}"# + "\n"
            try client.writeAll(Data(request.utf8))
            let line = try client.readLine()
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
        let (dropped, drop) = AsyncStream<RPCError>.makeStream()
        defer { drop.finish() }
        try await UnixSocket.withClient(
            at: socketPath, receiveTimeout: .seconds(2),
            serving: { ready in
                try await RPCServer(on: .socket(URL(filePath: socketPath.string)), allowedUID: Darwin.geteuid() &+ 1, onReady: ready, onDrop: { error in drop.yield(error) }) { (_: SocketRequest) in
                    Issue.record("Unauthorized peer reached the request handler")
                    return .value(nil)
                }.run()
            }
        ) { client in
            var drops = dropped.makeAsyncIterator()
            let failure = try #require(await drops.next(isolation: nil))
            let error = try #require(failure.reason[case: \.transport])
            expectNoDifference(error.domain, NSPOSIXErrorDomain)
            expectNoDifference(error.code, Int(Errno.permissionDenied.rawValue))
            expectNoDifference(try client.readLine(), Data())
        }
    }

    @Test func dropsLineOverflowErrorAndClosesConnectionWhenLineExceedsMaxBytes() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketPath = FilePath(directory.appending(component: "overflow.sock").path(percentEncoded: false))
        let (dropped, drop) = AsyncStream<RPCError>.makeStream()
        defer { drop.finish() }
        try await UnixSocket.withClient(
            at: socketPath,
            serving: { ready in
                try await RPCServer(on: .socket(URL(filePath: socketPath.string)), maxLineBytes: 32, onReady: ready, onDrop: { error in drop.yield(error) }) { (request: SocketRequest) in
                    request.response
                }.run()
            }
        ) { client in
            let oversized = String(repeating: "x", count: 64) + "\n"
            try client.writeAll(Data(oversized.utf8))
            var drops = dropped.makeAsyncIterator()
            let error = try #require(await drops.next(isolation: nil))
            #expect(error.reason.is(\.decodingFailed))
            let underlying = try #require(error.reason[case: \.decodingFailed])
            expectNoDifference(underlying.domain, String(reflecting: LineOverflowError.self))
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

        let error = try await #require(throws: RPCError.self) { try await RPCServer(on: .socket(URL(filePath: socketPath.string))) { (_: SocketRequest) in .value(nil) }.run() }
        #expect(error.reason.is(\.transport))
        #expect(FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)))
        #expect(try String(contentsOf: targetURL, encoding: .utf8) == "keep")
    }

    @Test func replacesStaleSocketAndRefusesActiveSocket() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let socketURL = directory.appending(component: "stale.sock")
        let socketPath = FilePath(socketURL.path(percentEncoded: false))

        let stale = try UnixSocket.bind(to: socketPath)
        _ = Darwin.close(stale.rawValue)

        try await UnixSocket.withClient(at: socketPath, serving: { ready in try await RPCServer(on: .socket(socketURL), onReady: ready) { (_: SocketRequest) in .value("ok") }.run() }) { client in
            let conflict = try await #require(throws: RPCError.self) { try await RPCServer(on: .socket(socketURL)) { (_: SocketRequest) in .value("conflict") }.run() }
            #expect(conflict.reason.is(\.transport))
            try client.writeAll(Data((#"{"jsonrpc":"2.0","id":2,"method":"ping","params":{"value":"hi"}}"# + "\n").utf8))
            let reply = try JSONDecoder().decode(JSONValue.self, from: client.readLine())
            expectNoDifference(reply, .object(["jsonrpc": .string("2.0"), "id": .integer(2), "result": .string("ok")]))
        }
    }
}
