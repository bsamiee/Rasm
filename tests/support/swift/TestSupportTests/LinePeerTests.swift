internal import CustomDump
internal import Foundation
internal import Network
internal import System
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

    @Test(.temporaryFolder) func aPipeRetainsEveryCoalescedLineAndTheUnfinishedPrefix() async throws {
        let pipe = try NamedPipe("lines")
        _ = try pipe.descriptor.writeAll("one\n\nsecond\nhalf".utf8)
        let batch = try await [pipe.line(within: .seconds(5)), pipe.line(within: .seconds(5)), pipe.line(within: .seconds(5))]
        expectNoDifference(batch, ["one", "", "second"])
        #expect(try await pipe.line(within: .zero) == nil)
        pipe.send("way")
        #expect(try await pipe.line(within: .seconds(5)) == "halfway")
    }

    @Test(.temporaryFolder) func aPipeReportsTheTruncatedTailExactlyOnce() async throws {
        let pipe = try NamedPipe("truncated", .readOnly)
        let writer = try FileDescriptor.open(pipe.path, .writeOnly, options: [.nonBlocking, .closeOnExec])
        _ = try writer.closeAfter { try writer.writeAll("complete\ncut".utf8) }
        #expect(try await pipe.line(within: .seconds(5)) == "complete")
        let cut = try await #require(throws: LinePeer.Truncated.self) { try await pipe.line(within: .seconds(5)) }
        #expect(cut.text == "cut")
        #expect(try await pipe.line(within: .seconds(5)) == nil)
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
