package import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

package let defaultMaxJSONLineBytes: Int = 16 << 20

// --- [ERRORS] --------------------------------------------------------------------------

package struct JSONLineOverflow: Error, Equatable, LocalizedError {
    package let limit: Int

    package init(limit: Int) { self.limit = limit }

    package var errorDescription: String? { "JSON line exceeded \(limit) bytes" }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct JSONLines<Bytes: AsyncIteratorProtocol<UInt8, Failure>, Failure: Error>: AsyncSequence, AsyncIteratorProtocol {
    var bytes: Bytes
    let maxBytes: Int?

    package func makeAsyncIterator() -> Self { self }

    package mutating func next(isolation actor: isolated any Actor?) async throws(Failure) -> Data? {
        var line = Data()
        repeat {
            switch try await bytes.next(isolation: actor) {
                case UInt8(ascii: "\n"): return line
                case let byte?:
                    if let maxBytes, line.count >= maxBytes { return nil }
                    line.append(byte)
                case nil: return line.isEmpty ? nil : line
            }
        } while true
    }
}

extension JSONLines: Sendable where Bytes: Sendable {}

package struct JSONLineChunks<Chunks: AsyncIteratorProtocol<Data, Failure>, Failure: Error>: AsyncSequence, AsyncIteratorProtocol {
    var chunks: Chunks
    let maxBytes: Int
    var buffer = Data()
    var cursor = 0
    var ended = false

    package func makeAsyncIterator() -> Self { self }

    package mutating func next(isolation actor: isolated any Actor?) async throws -> Data? {
        while true {
            if cursor < buffer.count, let newline = buffer[cursor...].firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[cursor..<newline])
                cursor = newline + 1
                if cursor == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    cursor = 0
                }
                guard line.count <= maxBytes else { throw JSONLineOverflow(limit: maxBytes) }
                return line
            }
            if cursor > 0 {
                buffer.removeSubrange(0..<cursor)
                cursor = 0
            }
            guard buffer.count <= maxBytes else { throw JSONLineOverflow(limit: maxBytes) }
            if ended {
                guard !buffer.isEmpty else { return nil }
                let tail = buffer
                buffer.removeAll(keepingCapacity: false)
                return tail
            }
            guard let chunk = try await chunks.next(isolation: actor) else {
                ended = true
                continue
            }
            if !chunk.isEmpty { buffer.append(chunk) }
        }
    }
}

extension JSONLineChunks: Sendable where Chunks: Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONEncoder {
    package static var jsonLines: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, target in try date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)).encode(to: target) }
        return encoder
    }

    package func encodeLine(_ value: some Encodable) throws -> Data {
        try encode(value) + [UInt8(ascii: "\n")]
    }
}

extension AsyncSequence where Element == UInt8 {
    package var jsonLines: JSONLines<AsyncIterator, Failure> { JSONLines(bytes: makeAsyncIterator(), maxBytes: nil) }
}

extension AsyncSequence where Element == Data {
    package func jsonLines(maxBytes: Int = defaultMaxJSONLineBytes) -> JSONLineChunks<AsyncIterator, Failure> {
        JSONLineChunks(chunks: makeAsyncIterator(), maxBytes: maxBytes)
    }
}
