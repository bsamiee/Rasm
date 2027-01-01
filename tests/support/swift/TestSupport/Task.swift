package import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never { package static func cancelCurrent() { unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() } } }

extension AsyncIteratorProtocol {
    package mutating func requireNext(isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #Testing::sourceLocation) async throws -> Element {
        try #require(try await next(isolation: isolation), sourceLocation: sourceLocation)
    }
}

extension AsyncSequence {
    package func requireFirst(isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #Testing::sourceLocation) async throws -> Element {
        var iterator = makeAsyncIterator()
        return try await iterator.requireNext(isolation: isolation, sourceLocation: sourceLocation)
    }
}
