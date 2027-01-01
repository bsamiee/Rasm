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

extension LinePeer {
    fileprivate mutating func exchange(_ request: String, expecting expected: JSONValue?, sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        try await send(request)
        let reply = try await next().map { line in try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) }
        #expect(reply == expected, sourceLocation: sourceLocation)
    }
}

extension URL {
    fileprivate var endpoint: NWEndpoint { .unix(path: path(percentEncoded: false)) }

    fileprivate func serving(
        configuration: Server.Configuration = .init(), onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, _ client: @escaping @Sendable (inout LinePeer) async throws -> Void
    ) async throws {
        try await withService { ready in
            try await Server(on: .socket(self), configuration: configuration, onReady: { ready(()) }, onDrop: onDrop) { (request: SocketRequest) in request.response }.run()
        } _: { _ in
            try await LinePeer.connected(to: endpoint, client)
        }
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
private let pong = answer(1, .string("hi"))

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.socketFolder, .timeLimit(.minutes(1))) struct UnixSocketServerTests {
    private let url: URL

    init() throws { url = try TemporaryFolder.current.url.appending(component: "rpc.sock") }

    private func expectRefusal(_ reason: Errno, sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        let failure = try await #require(throws: JSONRPCError.self, sourceLocation: sourceLocation) { try await Server(on: .socket(url)) { (_: SocketRequest) in .value(nil) }.run() }
        let socket = try #require(failure[case: \.socket], sourceLocation: sourceLocation)
        #expect(socket == (url, reason), sourceLocation: sourceLocation)
    }

    // --- [BINDING]

    @Test func answersFromAFileOfItsUserAloneAndRemovesItAtTheEnd() async throws {
        try await url.serving { peer in
            let socket = try Stat(url.localPath, flags: .symlinkNoFollow)
            #expect(socket.type == .socket)
            #expect(socket.permissions == .ownerReadWrite)
            try await peer.exchange(#"{"jsonrpc":"2.0","id":1,"method":"add","params":{"left":19,"right":23}}"#, expecting: answer(1, .integer(42)))
        }
        #expect(try url.status(followingLinks: false) == nil)
    }

    @Test func refusesALinkInPlaceOfTheSocketAndLeavesItsTarget() async throws {
        let target = url.deletingLastPathComponent().appending(component: "target.txt")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        try await expectRefusal(.notSocket)
        expectNoDifference(try String(contentsOf: url, encoding: .utf8), "keep")
    }

    @Test func takesThePlaceOfAServerThatLeftItsFile() async throws {
        let ended = url.deletingLastPathComponent().appending(component: "ended.sock")
        try await ended.serving { _ in try FileManager.default.linkItem(at: ended, to: url) }
        try #require(try url.status(followingLinks: false)?.type == .socket)
        try await url.serving { peer in try await peer.exchange(ping(), expecting: pong) }
    }

    @Test func refusesTheNameOfAServerThatRunsAndLeavesItReachable() async throws {
        try await url.serving { _ in
            try await expectRefusal(.addressInUse)
            try await LinePeer.connected(to: url.endpoint) { later in try await later.exchange(ping(), expecting: pong) }
        }
    }

    @Test func refusesTheNameOfAServerTooBusyToAnswer() async throws {
        try await occupying(url) {
            let before = try Stat(url.localPath, flags: .symlinkNoFollow).identity
            try await expectRefusal(.addressInUse)
            expectNoDifference(try Stat(url.localPath, flags: .symlinkNoFollow).identity, before)
        }
    }

    // --- [LIMITS]

    @Test(arguments: [0, -1]) func answersALineAtTheLimitAndClosesPastIt(slack: Int) async throws {
        let limit = ping().utf8.count + slack
        let dropped = Recorded<JSONRPCError>()
        try await url.serving(configuration: .init(maxMessageBytes: limit), onDrop: dropped.append) { peer in try await peer.exchange(ping(), expecting: slack == 0 ? pong : nil) }
        expectNoDifference(dropped.elements.map(\.[case: \.overflow]), slack == 0 ? [] : [limit])
    }

    @Test func refusesAConnectionPastTheLimitAndServesTheOneOpen() async throws {
        let dropped = Recorded<JSONRPCError>()
        try await url.serving(configuration: .init(maxConnections: 1), onDrop: dropped.append) { peer in
            try await peer.exchange(ping(), expecting: pong)
            try await LinePeer.connected(to: url.endpoint) { second in
                let refused = try await second.next()
                expectNoDifference(refused, nil)
            }
            try await peer.exchange(ping(), expecting: pong)
        }
        expectNoDifference(dropped.elements.map(\.reason), [JSONRPCError.atCapacity.reason])
    }

    @Test func aPeerRefusedDuringShutdownReadsItsEndWithoutAnotherArrival() async throws {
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
        try await LinePeer.connected(to: url.endpoint) { admitted in
            try await admitted.exchange(ping(), expecting: pong)
            async let shutdown: Void = {
                let rejection = try await dropped.value()
                #expect(rejection.is(\.atCapacity))
                server.cancel()
            }()
            try await LinePeer.connected(to: url.endpoint) { refused in
                let end = try await refused.next()
                expectNoDifference(end, nil)
            }
            try await shutdown
        }
        try await server.value
    }

    // --- [EXCHANGE]

    @Test func answersAClientThatAlreadyClosedItsInput() async throws {
        try await url.serving { _ in
            let bootstrap = ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true)
            let channel = try await bootstrap.connect(unixDomainSocketPath: url.localPath.string) { channel in
                channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel, configuration: .init(isOutboundHalfClosureEnabled: true)) }
            }
            let reply = try await channel.executeThenClose { inbound, outbound in
                try await outbound.write(ByteBuffer(string: ping() + "\n"))
                outbound.finish()
                return try await inbound.reduce(into: Data()) { bytes, chunk in bytes.append(contentsOf: chunk.readableBytesView) }
            }
            expectNoDifference(try JSONDecoder().decode(JSONValue.self, from: reply), pong)
        }
    }

    @Test func readsAReplyLargerThanOneSocketRead() async throws {
        let value = String(repeating: "λ", count: 1 << 18)
        try await url.serving { peer in try await peer.exchange(ping(value), expecting: answer(1, .string(value))) }
    }
}
