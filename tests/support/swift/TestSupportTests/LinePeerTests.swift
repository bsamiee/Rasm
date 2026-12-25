internal import CustomDump
internal import Foundation
internal import Network
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct LinePeerTests {
    private func answering(_ first: String, _ last: String, _ body: @escaping @Sendable (inout LinePeer) async throws -> Void) async throws {
        try await withService { ready in
            let listener = try NetworkListener { TCP() }
            listener.onStateUpdate { listener, state in
                switch (state, listener.port) {
                case (.ready, let port?): ready(port)
                default: ()
                }
            }
            try await listener.run { connection in
                _ = try await connection.receive(atLeast: 1, atMost: 64)
                try await connection.send(Data(first.utf8))
                try await connection.send(Data(last.utf8), endOfStream: true)
            }
        } _: { port in
            try await LinePeer.connected(to: .hostPort(host: .ipv4(.loopback), port: port), body)
        }
    }

    @Test func linesSplitAcrossPacketsArriveWhole() async throws {
        try await answering("fir", "st\nsecond\n") { peer in
            try await peer.send("go")
            let lines = [try await peer.next(), try await peer.next(), try await peer.next()]
            expectNoDifference(lines, ["first", "second", nil])
        }
    }

    @Test func aStreamEndingInsideALineIsNoLine() async throws {
        try await answering("whole\nc", "ut") { peer in
            try await peer.send("go")
            let whole = try await peer.next()
            let cut = await Result { try await peer.next() }
            expectNoDifference(whole, "whole")
            #expect(throws: LinePeer.Truncated.self) { try cut.get() }
        }
    }
}
