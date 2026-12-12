public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum JSONLines: Sendable {
    // --- [CONSTANTS]

    private static let newline = UInt8(ascii: "\n")
    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    // --- [SEQUENCES]

    public struct Chunks<Source: AsyncSequence<Data, Failure>, Failure: Error>: AsyncSequence {
        public struct AsyncIterator: AsyncIteratorProtocol {
            private var frames: AsyncCompactMapSequence<Frames, Data>.AsyncIterator

            fileprivate init(source: Source, maxBytes: Int) { frames = Frames(source: source, maxBytes: maxBytes).compactMap(\.self).makeAsyncIterator() }

            public mutating func next(isolation actor: isolated any Actor?) async throws -> Data? { try await frames.next(isolation: actor) }
        }

        fileprivate struct Frames: AsyncSequence {
            struct AsyncIterator: AsyncIteratorProtocol {
                var source: Source.AsyncIterator?
                let maxBytes: Int
                var pending: Data?
                var partial = Data()

                mutating func next(isolation actor: isolated any Actor?) async throws -> Data?? {
                    let chunk: Data?
                    do {
                        chunk =
                            switch pending.take() {
                            case let held?: held
                            case nil: try await source?.next(isolation: actor)
                            }
                    } catch {
                        source = nil
                        partial = Data()
                        throw error
                    }
                    switch chunk {
                    case let chunk?: return try frame(in: chunk)
                    case nil:
                        source = nil
                        let tail = exchange(&partial, with: Data())
                        return tail.isEmpty ? nil : .some(tail)
                    }
                }

                private mutating func frame(in chunk: Data) throws -> Data?? {
                    let remaining = maxBytes - partial.count
                    let searchLimit = remaining == Int.max ? remaining : remaining + 1
                    switch chunk.prefix(searchLimit).firstIndex(of: newline) {
                    case let boundary?:
                        partial.append(contentsOf: chunk[..<boundary])
                        let rest = chunk[chunk.index(after: boundary)...]
                        pending = rest.isEmpty ? nil : rest
                        return .some(exchange(&partial, with: Data()))
                    case nil where chunk.count <= remaining:
                        partial.append(chunk)
                        return .some(nil)
                    case nil:
                        source = nil
                        partial = Data()
                        throw LineOverflowError(limit: maxBytes)
                    }
                }
            }

            let source: Source
            let maxBytes: Int

            func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source: source.makeAsyncIterator(), maxBytes: maxBytes) }
        }

        let source: Source
        let maxBytes: Int

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source: source, maxBytes: maxBytes) }
    }

    // --- [CODING]

    public static func encode(_ value: some Encodable, using encoder: JSONEncoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)) throws -> Data {
        switch encoder.outputFormatting.intersection(.prettyPrinted) {
        case []:
            var line = try encoder.encode(value)
            line.append(newline)
            return line
        default: throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "JSON Lines requires a compact encoder"))
        }
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder = JSONDecoder(dateDecodingStrategy: .iso8601)) throws -> Value {
        let body = line.last == newline ? line.dropLast() : line
        switch body.first(where: { byte in byte == 0 || byte == newline }) {
        case let byte?: throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unexpected byte \(byte) in a JSON line"))
        case nil where body.starts(with: byteOrderMark): throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "A JSON line cannot begin with a UTF-8 byte order mark"))
        case nil where body.allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") || $0 == UInt8(ascii: "\r") }):
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "A JSON line must contain a value"))
        case nil:
            do { _ = try UTF8Span(validating: body.span) } catch { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid UTF-8", underlyingError: error)) }
            return try decoder.decode(type, from: body)
        }
    }

    public static func chunks<S: AsyncSequence<Data, Failure>, Failure>(_ source: S, maxBytes: Int = .max) -> Chunks<S, Failure> { Chunks(source: source, maxBytes: max(0, maxBytes)) }
}

extension JSONLines.Chunks: Sendable where Source: Sendable {}

extension JSONLines.Chunks.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}

extension JSONLines.Chunks.Frames.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}

// --- [ERRORS] --------------------------------------------------------------------------

public struct LineOverflowError: Error, Equatable, Sendable, LocalizedError {
    public let limit: Int

    public init(limit: Int) { self.limit = limit }

    public var errorDescription: String? { "JSON line exceeded \(limit) bytes" }
}
