public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum JSONLines: Sendable {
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
                        return tail.isEmpty || Task.isCancelled ? nil : .some(tail)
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
                    case nil: throw ended(by: .lineOverflow(limit: maxBytes))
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

    private static let newline = UInt8(ascii: "\n")

    public static func chunks<Source: AsyncSequence>(_ source: Source, maxBytes: Int = .max) -> Chunks<Source> where Source.Element == Data { Chunks(source: source, maxBytes: max(0, maxBytes)) }
}

extension JSONLines.Chunks: Sendable where Source: Sendable {}

extension JSONLines.Chunks.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}

extension JSONLines.Chunks.Frames.AsyncIterator: Sendable where Source.AsyncIterator: Sendable {}
