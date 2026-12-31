internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Reader<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var elements: AsyncStream<Element>.Iterator?
        fileprivate var refusal: Failure?
        fileprivate let conclude: @Sendable (_ isExhausted: Bool) -> Result<Void, Failure>?

        mutating func next() async throws(Failure) -> Element? { try await next(isolation: #isolation) }

        mutating func next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
            let element = await elements?.next(isolation: actor)
            let ending = elements == nil ? refusal.take().map(Result.failure) : conclude(element == nil)
            elements = element == nil || ending != nil ? nil : elements
            try ending?.get()
            return ending == nil ? element : nil
        }
    }

    private let unclaimed: Mutex<AsyncStream<Element>?>
    private let busy: Failure
    private let conclude: @Sendable (_ isExhausted: Bool) -> Result<Void, Failure>?

    init(_ elements: AsyncStream<Element>, busy: Failure, concluding conclude: @escaping @Sendable (_ isExhausted: Bool) -> Result<Void, Failure>?) {
        unclaimed = Mutex(elements)
        (self.busy, self.conclude) = (busy, conclude)
    }

    func makeAsyncIterator() -> AsyncIterator {
        let elements = unclaimed.withLock { $0.take() }
        return AsyncIterator(elements: elements?.makeAsyncIterator(), refusal: elements == nil ? busy : nil, conclude: conclude)
    }
}
