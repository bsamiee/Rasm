internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import JSONRPC
internal import NIOCore
internal import NIOPosix
internal import Network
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

private func serving(
    at url: URL, configuration: Server.Configuration = .init(), onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, _ client: @escaping @Sendable (inout LinePeer) async throws -> Void
) async throws {
    try await withService { ready in
        try await Server(on: .socket(url), configuration: configuration, onReady: { ready(()) }, onDrop: onDrop) { (request: SocketRequest) in request.response }.run()
    } _: { _ in
        try await LinePeer.connected(to: .unix(path: url.path(percentEncoded: false)), client)
    }
}

private func occupying(_ url: URL, _ body: () async throws -> Void) async throws {
    let path = url.path(percentEncoded: false)
    let group = MultiThreadedEventLoopGroup.singleton
    let claim = OwnedFileDescriptor(try FileDescriptor.open(FilePath(path + ".lock"), .readWrite, options: .create, permissions: .ownerReadWrite))
    defer { extendLifetime(claim) }
    try #require(try claim.descriptor.tryLock(.exclusive))
    let owner = try await ServerBootstrap(group: group).serverChannelOption(.backlog, value: 1).serverChannelOption(.autoRead, value: false).bind(unixDomainSocketPath: path).get()
    defer { await withTaskCancellationShield { _ = await Result { try await owner.close() } } }
    let queued = try await ClientBootstrap(group: group).connect(unixDomainSocketPath: path).get()
    defer { await withTaskCancellationShield { _ = await Result { try await queued.close() } } }
    try await body()
}

private func ping(_ value: String = "hi") -> String { #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"value":"\#(value)"}}"# }
private func pong(_ value: String = "hi") -> String { #"{"id":1,"jsonrpc":"2.0","result":"\#(value)"}"# }

private func sorted(_ line: String?) throws -> String? {
    try line.map { line in String(decoding: try JSONEncoder(outputFormatting: .sortedKeys).encode(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))), as: UTF8.self) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.socketFolder, .timeLimit(.minutes(1))) struct UnixSocketServerTests {

    // --- [BINDING]

    @Test func answersFromAFileOfItsUserAloneAndRemovesItAtTheEnd() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "rpc.sock")
        try await serving(at: url) { peer in
            expectNoDifference(try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int, 0o600)
            try await peer.send(#"{"jsonrpc":"2.0","id":1,"method":"add","params":{"left":19,"right":23}}"#)
            let answer = try await peer.next()
            expectNoDifference(try sorted(answer), #"{"id":1,"jsonrpc":"2.0","result":42}"#)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func refusesALinkInPlaceOfTheSocketAndLeavesItsTarget() async throws {
        let folder = try TemporaryFolder.current.url
        let (target, link) = (folder.appending(component: "target.txt"), folder.appending(component: "link.sock"))
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let refused = try await #require(throws: JSONRPCError.self) { try await Server(on: .socket(link)) { (_: SocketRequest) in .value(nil) }.run() }
        #expect(try #require(refused[case: \.socket]) == (link, .notSocket))
        expectNoDifference(try String(contentsOf: link, encoding: .utf8), "keep")
    }

    @Test func takesThePlaceOfAServerThatLeftItsFile() async throws {
        let folder = try TemporaryFolder.current.url
        let (ended, stale) = (folder.appending(component: "ended.sock"), folder.appending(component: "stale.sock"))
        try await serving(at: ended) { _ in try FileManager.default.linkItem(at: ended, to: stale) }
        try #require(FileManager.default.fileExists(atPath: stale.path(percentEncoded: false)))
        try await serving(at: stale) { peer in
            try await peer.send(ping())
            let answer = try await peer.next()
            expectNoDifference(try sorted(answer), pong())
        }
    }

    @Test func refusesTheNameOfAServerThatRunsAndLeavesItReachable() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "running.sock")
        try await serving(at: url) { _ in
            let refused = try await #require(throws: JSONRPCError.self) { try await Server(on: .socket(url)) { (_: SocketRequest) in .value(nil) }.run() }
            #expect(try #require(refused[case: \.socket]) == (url, .addressInUse))
            try await LinePeer.connected(to: .unix(path: url.path(percentEncoded: false))) { later in
                try await later.send(ping())
                let answer = try await later.next()
                expectNoDifference(try sorted(answer), pong())
            }
        }
    }

    @Test func refusesTheNameOfAServerTooBusyToAnswer() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "busy.sock")
        try await occupying(url) {
            let before = try Stat(url.localPath, flags: .symlinkNoFollow).identity
            let refused = try await #require(throws: JSONRPCError.self) { try await Server(on: .socket(url)) { (_: SocketRequest) in .value(nil) }.run() }
            #expect(try #require(refused[case: \.socket]) == (url, .addressInUse))
            expectNoDifference(try Stat(url.localPath, flags: .symlinkNoFollow).identity, before)
        }
    }

    // --- [LIMITS]

    @Test(arguments: [(0, true), (-1, false)]) func answersALineAtTheLimitAndClosesPastIt(slack: Int, isAnswered: Bool) async throws {
        let limit = ping().utf8.count + slack
        let dropped = Recorded<JSONRPCError>()
        try await serving(
            at: try TemporaryFolder.current.url.appending(component: "limit.sock"), configuration: .init(maxMessageBytes: limit), onDrop: { error in dropped.append(error) },
            { peer in
                try await peer.send(ping())
                let answer = try await peer.next()
                expectNoDifference(try sorted(answer), isAnswered ? pong() : nil)
            })
        expectNoDifference(dropped.elements.map(\.[case: \.overflow]), isAnswered ? [] : [limit])
    }

    @Test func refusesAConnectionPastTheLimitAndServesTheOneOpen() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "full.sock")
        let dropped = Recorded<JSONRPCError>()
        try await serving(
            at: url, configuration: .init(maxConnections: 1), onDrop: { error in dropped.append(error) },
            { peer in
                try await peer.send(ping())
                let answer = try await peer.next()
                expectNoDifference(try sorted(answer), pong())
                try await LinePeer.connected(to: .unix(path: url.path(percentEncoded: false))) { second in
                    let refused = try await second.next()
                    expectNoDifference(refused, nil)
                }
                try await peer.send(ping())
                let next = try await peer.next()
                expectNoDifference(try sorted(next), pong())
            })
        expectNoDifference(dropped.elements.map(\.reason), [JSONRPCError.atCapacity.reason])
    }

    @Test func aPeerRefusedDuringShutdownReadsItsEndWithoutAnotherArrival() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "race.sock")
        let ready = Deferred<Void, Never>()
        let dropped = Deferred<JSONRPCError, Never>()
        let server = Task {
            try await Server(on: .socket(url), configuration: .init(maxConnections: 1), onReady: { ready.resolve() }, onDrop: { error in dropped.resolve(error) }) { (request: SocketRequest) in
                request.response
            }.run()
        }
        defer {
            server.cancel()
            _ = await server.result
        }
        try await ready.value()
        try await LinePeer.connected(to: .unix(path: url.path(percentEncoded: false))) { admitted in
            try await admitted.send(ping())
            let answer = try await admitted.next()
            expectNoDifference(try sorted(answer), pong())
            async let shutdown: Void = {
                let rejection = try await dropped.value()
                #expect(rejection.is(\.atCapacity))
                server.cancel()
            }()
            try await LinePeer.connected(to: .unix(path: url.path(percentEncoded: false))) { refused in
                let end = try await refused.next()
                expectNoDifference(end, nil)
            }
            try await shutdown
        }
        try await server.value
    }

    // --- [EXCHANGE]

    @Test func answersAClientThatAlreadyClosedItsInput() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "half.sock")
        try await serving(at: url) { _ in
            let bootstrap = ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true)
            let channel = try await bootstrap.connect(unixDomainSocketPath: url.localPath.string) { channel in
                channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel, configuration: .init(isOutboundHalfClosureEnabled: true)) }
            }
            let reply = try await channel.executeThenClose { inbound, outbound in
                try await outbound.write(ByteBuffer(string: ping() + "\n"))
                outbound.finish()
                return try await inbound.reduce(into: Data()) { bytes, chunk in bytes.append(contentsOf: chunk.readableBytesView) }
            }
            expectNoDifference(try sorted(String(decoding: reply, as: UTF8.self)), pong())
        }
    }

    @Test func readsAReplyLargerThanOneSocketRead() async throws {
        let value = String(repeating: "λ", count: 1 << 18)
        try await serving(at: try TemporaryFolder.current.url.appending(component: "echo.sock")) { peer in
            try await peer.send(ping(value))
            let answer = try await peer.next()
            expectNoDifference(try sorted(answer), pong(value))
        }
    }
}
