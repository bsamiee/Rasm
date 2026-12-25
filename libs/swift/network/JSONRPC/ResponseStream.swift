// --- [TYPES] ---------------------------------------------------------------------------

public struct ResponseStream<Item: Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var pull: (@Sendable () async throws(Failure) -> [Item]?)?

        public mutating func next() async throws(Failure) -> [Item]? { try await next(isolation: #isolation) }

        public mutating func next(isolation _: isolated (any Actor)?) async throws(Failure) -> [Item]? {
            let answered = await Result { () async throws(Failure) in try await pull?() }
            pull =
                switch answered {
                case .success(.some): pull
                case .success(nil), .failure: nil
                }
            return try answered.get()
        }
    }

    let pull: @Sendable () async throws(Failure) -> [Item]?

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(pull: pull) }
}
