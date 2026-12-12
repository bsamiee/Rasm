public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum JSONLines: Sendable {
    // --- [CONSTANTS]

    private static let newline = UInt8(ascii: "\n")
    fileprivate static let iso8601Format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    // --- [SEQUENCES]

    public struct Chunks<Source: AsyncSequence<Data, Failure>, Failure: Error>: AsyncSequence {
        public struct AsyncIterator: AsyncIteratorProtocol {
            var chunks: Source.AsyncIterator
            let maxBytes: Int
            var pending = Data()
            var ended = false

            public mutating func next(isolation actor: isolated any Actor?) async throws -> Data? {
                var line = Data()
                while !ended {
                    let remaining = maxBytes - line.count
                    let searchLimit = remaining == Int.max ? remaining : remaining + 1
                    if let boundary = pending.prefix(searchLimit).firstIndex(of: newline) {
                        line.append(contentsOf: pending[..<boundary])
                        pending = pending[pending.index(after: boundary)...]
                        return line
                    }
                    guard pending.count <= remaining else { throw LineOverflowError(limit: maxBytes) }
                    line.append(pending)
                    pending = Data()
                    switch try await chunks.next(isolation: actor) {
                    case let chunk?: pending = chunk
                    case nil: ended = true
                    }
                }
                return line.isEmpty ? nil : line
            }
        }

        let source: Source
        let maxBytes: Int

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(chunks: source.makeAsyncIterator(), maxBytes: maxBytes) }
    }

    // --- [CODING]

    public enum KeyOrder: Sendable { case unspecified, sorted }
    public enum Layout: Sendable { case compact, pretty }

    public static func encoder(keyOrder: KeyOrder = .unspecified, layout: Layout = .compact, dates: JSONEncoder.DateEncodingStrategy = .fractionalISO8601) -> JSONEncoder {
        let order: JSONEncoder.OutputFormatting =
            switch keyOrder {
            case .unspecified: []
            case .sorted: .sortedKeys
            }
        let spacing: JSONEncoder.OutputFormatting =
            switch layout {
            case .compact: []
            case .pretty: .prettyPrinted
            }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, order, spacing]
        encoder.dateEncodingStrategy = dates
        return encoder
    }

    public static func decoder(dates: JSONDecoder.DateDecodingStrategy = .fractionalISO8601, keys: JSONDecoder.KeyDecodingStrategy = .useDefaultKeys) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = dates
        decoder.keyDecodingStrategy = keys
        return decoder
    }

    public static func encode(_ value: some Encodable, using encoder: JSONEncoder = Self.encoder()) throws -> Data {
        guard !encoder.outputFormatting.contains(.prettyPrinted) else {
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "JSON Lines requires a compact encoder"))
        }
        var line = try encoder.encode(FiniteFloatEncoder(value))
        line.append(newline)
        return line
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder = Self.decoder()) throws -> Value {
        let body = line.last == newline ? line.dropLast() : line
        guard !body.contains(where: { byte in byte == 0 || byte == newline }) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected one JSON line"))
        }
        do { _ = try UTF8Span(validating: body.span) } catch { throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Invalid UTF-8", underlyingError: error)) }
        return try decoder.decode(type, from: body)
    }

    public static func chunks<S: AsyncSequence<Data, Failure>, Failure>(_ source: S, maxBytes: Int = .max) -> Chunks<S, Failure> { Chunks(source: source, maxBytes: max(0, maxBytes)) }
}

extension JSONLines.Chunks: Sendable where Source: Sendable {}

extension JSONLines.Chunks.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}

// --- [ERRORS] --------------------------------------------------------------------------

public struct LineOverflowError: Error, Equatable, Sendable, LocalizedError {
    public let limit: Int

    public init(limit: Int) { self.limit = limit }

    public var errorDescription: String? { "JSON line exceeded \(limit) bytes" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Date { public init(iso8601 text: String) throws { do { self = try Date(text, strategy: JSONLines.iso8601Format) } catch { self = try Date(text, strategy: .iso8601) } } }

extension JSONEncoder.DateEncodingStrategy { public static var fractionalISO8601: Self { .custom { date, target in try date.formatted(JSONLines.iso8601Format).encode(to: target) } } }

extension JSONDecoder.DateDecodingStrategy { public static var fractionalISO8601: Self { .custom { decoder in try Date(iso8601: decoder.singleValueContainer().decode(String.self)) } } }
