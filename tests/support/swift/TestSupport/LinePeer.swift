internal import Foundation
public import Network

// --- [TYPES] ---------------------------------------------------------------------------

public struct LinePeer: ~Copyable, Sendable {
    public struct Truncated: Error, Equatable { public let text: String }

    private let connection: NetworkConnection<TCP>
    private var unread = Data()
    private var hasEnded = false

    public static func connected(to endpoint: NWEndpoint, _ body: (inout LinePeer) async throws -> Void) async throws {
        try await withNetworkConnection(to: endpoint) {
            TCP()
        } _: { connection in
            var peer = Self(connection: connection)
            try await body(&peer)
        }
    }

    public func send(_ lines: String...) async throws { try await connection.send(Data(lines.flatMap { line in "\(line)\n".utf8 })) }

    public mutating func next() async throws -> String? {
        switch (unread.firstIndex(of: UInt8(ascii: "\n")), hasEnded) {
        case (let end?, _):
            let line = String(decoding: unread[..<end], as: UTF8.self)
            unread = unread[unread.index(after: end)...]
            return line
        case (nil, false):
            let received = try await connection.receive(atLeast: 1, atMost: 65_536)
            unread.append(received.content)
            hasEnded = received.metadata.endOfStream
            return try await next()
        case (nil, true) where unread.isEmpty: return nil
        case (nil, true): throw Truncated(text: String(decoding: unread, as: UTF8.self))
        }
    }
}
