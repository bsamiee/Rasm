public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum JSONLines: Sendable {
    // --- [CONFIGURATION]

    public struct Configuration: Equatable, Sendable {
        public var maxBytes: Int

        public init(maxBytes: Int = .max) { self.maxBytes = max(0, maxBytes) }
    }

    // --- [CONSTANTS]

    private static let newline = UInt8(ascii: "\n")
    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    // --- [SEQUENCES]

    public struct Chunks<Source: AsyncSequence>: AsyncSequence where Source.Element == Data {
        public struct AsyncIterator: AsyncIteratorProtocol {
            private var frames: AsyncCompactMapSequence<Frames, Data>.AsyncIterator

            fileprivate init(source: Source, maxBytes: Int) { frames = Frames(source: source, maxBytes: maxBytes).compactMap(\.self).makeAsyncIterator() }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws(CodingError) -> Data? { try await frames.next(isolation: actor) }
        }

        fileprivate struct Frames: AsyncSequence {
            struct AsyncIterator: AsyncIteratorProtocol {
                var source: Source.AsyncIterator?
                let maxBytes: Int
                var pending: Data?
                var partial = Data()

                mutating func next(isolation actor: isolated (any Actor)?) async throws(CodingError) -> Data?? {
                    let chunk: Result<Data?, CodingError> =
                        switch pending.take() {
                        case let held?: .success(held)
                        case nil: await Result { () async throws(CodingError) in try await CodingError.catching { try await source?.next(isolation: actor) } }
                        }
                    switch chunk {
                    case .success(let chunk?): return try frame(in: chunk)
                    case .success(nil):
                        source = nil
                        let tail = exchange(&partial, with: Data())
                        return tail.isEmpty ? nil : .some(tail)
                    case .failure(let failure): throw ended(by: failure)
                    }
                }

                private mutating func frame(in chunk: Data) throws(CodingError) -> Data?? {
                    let remaining = maxBytes - partial.count
                    switch chunk.prefix(remaining == .max ? remaining : remaining + 1).firstIndex(of: newline) {
                    case let boundary?:
                        partial.append(contentsOf: chunk[..<boundary])
                        let rest = chunk[chunk.index(after: boundary)...]
                        pending = rest.isEmpty ? nil : rest
                        return .some(exchange(&partial, with: Data()))
                    case nil where chunk.count <= remaining:
                        partial.append(chunk)
                        return .some(nil)
                    case nil: throw ended(by: CodingError(.lineOverflow(limit: maxBytes)))
                    }
                }

                private mutating func ended(by failure: CodingError) -> CodingError {
                    source = nil
                    partial = Data()
                    return failure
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

    public static func encode(
        _ value: some Encodable, using encoder: JSONEncoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    ) throws(CodingError) -> Data {
        switch encoder.outputFormatting.intersection(.prettyPrinted) {
        case []: try CodingError.catching { try encoder.encode(value) } + [newline]
        default: throw CodingError(.prettyPrinted)
        }
    }

    public static func decode<Value: Decodable>(
        _ type: Value.Type, from line: Data, using decoder: JSONDecoder = JSONDecoder(dateDecodingStrategy: .iso8601)
    ) throws(CodingError) -> Value {
        let body = line.last == newline ? line.dropLast() : line
        return switch body.indices.first(where: { index in body[index] == 0 || body[index] == newline }) {
        case let stray?: throw CodingError(.unexpectedByte(body[stray], offset: body.distance(from: body.startIndex, to: stray)))
        case nil where body.starts(with: byteOrderMark): throw CodingError(.byteOrderMark)
        case nil where body.allSatisfy({ byte in byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r") }): throw CodingError(.blankLine)
        case nil:
            try CodingError.catching {
                _ = try UTF8Span(validating: body.span)
                return try decoder.decode(type, from: body)
            }
        }
    }

    public static func chunks<Source: AsyncSequence>(_ source: Source, configuration: Configuration) -> Chunks<Source> where Source.Element == Data {
        Chunks(source: source, maxBytes: configuration.maxBytes)
    }

    public static func chunks<Source: AsyncSequence>(_ source: Source, maxBytes: Int = .max) -> Chunks<Source> where Source.Element == Data {
        chunks(source, configuration: Configuration(maxBytes: maxBytes))
    }
}

extension JSONLines.Chunks: Sendable where Source: Sendable {}

extension JSONLines.Chunks.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}

extension JSONLines.Chunks.Frames.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}
