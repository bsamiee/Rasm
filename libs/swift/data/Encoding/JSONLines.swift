package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package enum JSONLines {
    // --- [CONSTANTS]

    package static let defaultMaxBytes: Int = 16 << 20
    private static let newline = UInt8(ascii: "\n")

    // --- [ERRORS]

    package struct Overflow: Error, Equatable, LocalizedError {
        package let limit: Int

        package init(limit: Int) { self.limit = limit }

        package var errorDescription: String? { "JSON line exceeded \(limit) bytes" }
    }

    // --- [SEQUENCES]

    package struct Bytes<Source: AsyncIteratorProtocol<UInt8, Failure>, Failure: Error>: AsyncSequence, AsyncIteratorProtocol {
        var bytes: Source
        let maxBytes: Int

        package func makeAsyncIterator() -> Self { self }

        package mutating func next(isolation actor: isolated any Actor?) async throws -> Data? {
            var line = Data()
            while let byte = try await bytes.next(isolation: actor) {
                if byte == newline { return line }
                guard line.count < maxBytes else { throw Overflow(limit: maxBytes) }
                line.append(byte)
            }
            return line.isEmpty ? nil : line
        }
    }

    package struct Chunks<Source: AsyncIteratorProtocol<Data, Failure>, Failure: Error>: AsyncSequence, AsyncIteratorProtocol {
        var chunks: Source
        let maxBytes: Int
        var pending = Data()
        var ended = false

        package func makeAsyncIterator() -> Self { self }

        package mutating func next(isolation actor: isolated any Actor?) async throws -> Data? {
            var line = Data()
            while !ended {
                let remaining = maxBytes - line.count
                let searchLimit = remaining == Int.max ? remaining : remaining + 1
                if let boundary = pending.prefix(searchLimit).firstIndex(of: newline) {
                    line.append(contentsOf: pending[..<boundary])
                    pending = pending[pending.index(after: boundary)...]
                    return line
                }
                guard pending.count <= remaining else { throw Overflow(limit: maxBytes) }
                line.append(pending)
                pending = Data()
                if let chunk = try await chunks.next(isolation: actor) { pending = chunk } else { ended = true }
            }
            return line.isEmpty ? nil : line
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
        guard !encoder.outputFormatting.contains(.prettyPrinted) else {
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "JSON Lines requires a compact encoder"))
        }
        var line = try encoder.encode(value)
        line.append(newline)
        return line
    }

    package static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder) throws -> Value {
        let body = line.last == newline ? line.dropLast() : line
        guard !body.contains(where: { byte in byte == 0 || byte == newline }) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected one JSON line"))
        }
        do {
            _ = try UTF8Span(validating: body.span)
        } catch {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Invalid UTF-8", underlyingError: error))
        }
        return try decoder.decode(type, from: body)
    }

    package static func bytes<S: AsyncSequence<UInt8, Failure>, Failure>(_ source: S, maxBytes: Int = defaultMaxBytes) -> Bytes<S.AsyncIterator, Failure> {
        Bytes(bytes: source.makeAsyncIterator(), maxBytes: max(0, maxBytes))
    }

    package static func chunks<S: AsyncSequence<Data, Failure>, Failure>(_ source: S, maxBytes: Int = defaultMaxBytes) -> Chunks<S.AsyncIterator, Failure> {
        Chunks(chunks: source.makeAsyncIterator(), maxBytes: max(0, maxBytes))
    }
}

extension JSONLines.Bytes: Sendable where Source: Sendable {}

extension JSONLines.Chunks: Sendable where Source: Sendable {}
