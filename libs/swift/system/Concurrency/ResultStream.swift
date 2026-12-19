// --- [MODELS] --------------------------------------------------------------------------

public struct ResultStream<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct Iterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var arrivals: AsyncStream<Result<Element, Failure>>.Iterator?

        public mutating func next() async throws(Failure) -> Element? { try await next(isolation: #isolation) }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch await arrivals?.next(isolation: actor) {
            case .success(let value): return value
            case .failure(let failure):
                arrivals = nil
                throw failure
            case nil:
                arrivals = nil
                return nil
            }
        }
    }

    private let arrivals: AsyncStream<Result<Element, Failure>>

    public init(_ arrivals: AsyncStream<Result<Element, Failure>>) { self.arrivals = arrivals }

    public func makeAsyncIterator() -> Iterator { Iterator(arrivals: arrivals.makeAsyncIterator()) }
}
