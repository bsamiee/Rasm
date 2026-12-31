package import Foundation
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

    public func send(_ lines: String...) async throws { try await connection.send(Data(lines.lazy.flatMap { line in "\(line)\n".utf8 })) }

    public mutating func next() async throws -> String? {
        var line = try Self.next(in: &unread, atEnd: hasEnded)
        while line == nil, !hasEnded {
            let received = try await connection.receive(atLeast: 1, atMost: 65_536)
            let scanned = unread.count
            unread.append(received.content)
            hasEnded = received.metadata.endOfStream
            line = try Self.next(in: &unread, atEnd: hasEnded, skipping: scanned)
        }
        return line
    }

    package static func next(in bytes: inout Data, atEnd: Bool, skipping scanned: Int = 0) throws(Truncated) -> String? {
        switch bytes.dropFirst(scanned).firstIndex(of: UInt8(ascii: "\n")) {
        case let end?:
            defer { bytes = bytes[bytes.index(after: end)...] }
            return String(decoding: bytes[..<end], as: UTF8.self)
        case nil where atEnd && !bytes.isEmpty: throw Truncated(text: String(decoding: exchange(&bytes, with: Data()), as: UTF8.self))
        case nil: return nil
        }
    }
}
