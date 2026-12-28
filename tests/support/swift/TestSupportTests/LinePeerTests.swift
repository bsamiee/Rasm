internal import CustomDump
internal import Foundation
internal import Network
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct LinePeerTests {
    @Test func aPeerWritesOneLineFeedAfterEachLine() async throws {
        let request = Data("first\nآخر\n".utf8)
        try await withService { ready in
            let listener = try NetworkListener { TCP() }
            listener.onStateUpdate { listener, state in
                switch (state, listener.port) {
                case (.ready, let port?): ready(port)
                default: ()
                }
            }
            try await listener.run { connection in
                let received = try await connection.receive(exactly: request.count)
                try await connection.send(received.content == request ? Data("accepted\n".utf8) : received.content, endOfStream: true)
            }
        } _: { port in
            try await LinePeer.connected(to: .hostPort(host: .ipv4(.loopback), port: port)) { peer in
                try await peer.send("first", "آخر")
                let lines = [try await peer.next(), try await peer.next()]
                expectNoDifference(lines, ["accepted", nil])
            }
        }
    }

    @Test func aSplitScalarAndCoalescedLinesPrecedeTheTruncatedTail() throws {
        var bytes = Data([0xC3])
        #expect(try LinePeer.next(in: &bytes, atEnd: false) == nil)
        bytes.append(0xA9)
        #expect(try LinePeer.next(in: &bytes, atEnd: false, skipping: 1) == nil)
        bytes.append(contentsOf: "\nsecond\ncut".utf8)
        let lines = try [LinePeer.next(in: &bytes, atEnd: true, skipping: 2), LinePeer.next(in: &bytes, atEnd: true)]
        expectNoDifference(lines, ["é", "second"])
        let cut = try #require(throws: LinePeer.Truncated.self) { try LinePeer.next(in: &bytes, atEnd: true) }
        #expect(cut.text == "cut")
        #expect(try LinePeer.next(in: &bytes, atEnd: true) == nil)
    }
}
