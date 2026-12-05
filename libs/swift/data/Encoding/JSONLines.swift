package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package enum JSONLines {
    // --- [CONSTANTS]

    package static let defaultMaxBytes: Int = 16 << 20

    // --- [ERRORS]

    package struct Overflow: Error, Equatable, LocalizedError {
        package let limit: Int

        package init(limit: Int) { self.limit = limit }

        package var errorDescription: String? { "JSON line exceeded \(limit) bytes" }
    }

    // --- [SEQUENCES]

    package struct Bytes<Source: AsyncIteratorProtocol<UInt8, Failure>, Failure: Error>: AsyncSequence, AsyncIteratorProtocol {
        var bytes: Source

        package func makeAsyncIterator() -> Self { self }

        package mutating func next(isolation actor: isolated any Actor?) async throws(Failure) -> Data? {
            var line = Data()
            repeat {
                switch try await bytes.next(isolation: actor) {
                    case UInt8(ascii: "\n"): return line
                    case let byte?: line.append(byte)
                    case nil: return line.isEmpty ? nil : line
                }
            } while true
        }
    }

    package struct Chunks<Source: AsyncIteratorProtocol<Data, Failure>, Failure: Error>: AsyncSequence, AsyncIteratorProtocol {
        var chunks: Source
        let maxBytes: Int
        var buffer = Data()
        var cursor = 0
        var scanned = 0
        var ended = false

        package func makeAsyncIterator() -> Self { self }

        package mutating func next(isolation actor: isolated any Actor?) async throws -> Data? {
            while true {
                if let newline = buffer[scanned...].firstIndex(of: UInt8(ascii: "\n")) {
                    guard newline - cursor <= maxBytes else { throw Overflow(limit: maxBytes) }
                    let line = Data(buffer[cursor..<newline])
                    cursor = newline + 1
                    scanned = cursor
                    if cursor == buffer.count {
                        buffer.removeAll(keepingCapacity: true)
                        (cursor, scanned) = (0, 0)
                    }
                    return line
                }
                if cursor > 0 {
                    buffer.removeSubrange(0..<cursor)
                    cursor = 0
                }
                scanned = buffer.count
                if ended {
                    guard !buffer.isEmpty else { return nil }
                    guard buffer.count <= maxBytes else { throw Overflow(limit: maxBytes) }
                    let tail = buffer
                    buffer.removeAll(keepingCapacity: false)
                    scanned = 0
                    return tail
                }
                guard let chunk = try await chunks.next(isolation: actor) else {
                    ended = true
                    continue
                }
                guard !chunk.isEmpty else { continue }
                guard let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) else {
                    guard buffer.count + chunk.count <= maxBytes else { throw Overflow(limit: maxBytes) }
                    buffer.append(chunk)
                    scanned = buffer.count
                    continue
                }
                let head = chunk[..<newline]
                guard buffer.count + head.count <= maxBytes else { throw Overflow(limit: maxBytes) }
                let line = buffer.isEmpty ? Data(head) : buffer + head
                buffer.removeAll(keepingCapacity: true)
                let remainder = chunk[chunk.index(after: newline)...]
                if !remainder.isEmpty { buffer.append(remainder) }
                (cursor, scanned) = (0, 0)
                return line
            }
        }
    }

    // --- [CODING]

    package static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, target in try date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)).encode(to: target) }
        return encoder
    }

    package static func encode(_ value: some Encodable, using encoder: JSONEncoder = Self.encoder) throws -> Data {
        try encoder.encode(value) + [UInt8(ascii: "\n")]
    }

    package static func bytes<S: AsyncSequence<UInt8, Failure>, Failure>(_ source: S) -> Bytes<S.AsyncIterator, Failure> {
        Bytes(bytes: source.makeAsyncIterator())
    }

    package static func chunks<S: AsyncSequence<Data, Failure>, Failure>(_ source: S, maxBytes: Int = defaultMaxBytes) -> Chunks<S.AsyncIterator, Failure> {
        Chunks(chunks: source.makeAsyncIterator(), maxBytes: maxBytes)
    }
}

extension JSONLines.Bytes: Sendable where Source: Sendable {}

extension JSONLines.Chunks: Sendable where Source: Sendable {}
