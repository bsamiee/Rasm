public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct AggregateError<Element: Sendable>: Error {
    public let first: Element
    public let remaining: [Element]

    public init(first: Element, remaining: [Element] = []) {
        self.first = first
        self.remaining = remaining
    }

    public init?(_ errors: some Collection<Element>) {
        guard let first = errors.first else { return nil }
        self.init(first: first, remaining: Array(errors.dropFirst()))
    }

    public var errors: [Element] { [first] + remaining }
}

extension AggregateError: Equatable where Element: Equatable {}

extension AggregateError: CustomNSError, LocalizedError where Element: Error {
    public var errorDescription: String? { errors.map(\.localizedDescription).joined(separator: "\n") }

    public var errorUserInfo: [String: Any] { [NSMultipleUnderlyingErrorsKey: errors] }
}

extension AggregateError: ErrorFactFormattable { public func formattedFact() -> String? { errors.compactMap { element in formatErrorFact(element) }.joinedFact(separator: "\n") } }

extension AggregateError {
    public static func combine<each Value>(_ results: repeat Result<each Value, Self>) -> Result<(repeat each Value), Self> {
        var errors: [Element] = []
        for case .failure(let error) in repeat each results { errors += error.errors }
        return Self(errors).map(Result.failure) ?? Result { () throws(Self) in (repeat try (each results).get()) }
    }

    public static func traverse<Item, Value>(_ items: some Sequence<Item>, _ transform: (Item) -> Result<Value, Self>) -> Result<[Value], Self> {
        let results = items.map(transform)
        let errors = results.flatMap { result -> [Element] in
            switch result {
            case .success: []
            case .failure(let error): error.errors
            }
        }
        return Self(errors).map(Result.failure) ?? Result { () throws(Self) in try results.map { result throws(Self) in try result.get() } }
    }

    public static func lift<Success, Failure: Error>(_ result: Result<Success, Failure>, _ transform: (Failure) -> Element) -> Result<Success, Self> {
        result.mapError { error in Self(first: transform(error)) }
    }
}

extension AggregateError where Element: Error {
    public static func reconcile<Value>(_ primary: Result<Value, Element>, cleanup: Result<Void, Element>, combine: (Element, Element) -> Element) throws(Element) -> Value {
        switch (primary, cleanup) {
        case (.success(let value), .success): value
        case (.failure(let failure), .success), (.success, .failure(let failure)): throw failure
        case (.failure(let failure), .failure(let closing)): throw combine(failure, closing)
        }
    }

    public static func withCleanup<Value>(_ body: () throws(Element) -> Value, cleanup: () throws(Element) -> Void, combine: (Element, Element) -> Element) throws(Element) -> Value {
        let primary = Result { () throws(Element) in try body() }
        let closing = Result { () throws(Element) in try cleanup() }
        return try reconcile(primary, cleanup: closing, combine: combine)
    }

    public static func withCleanup<Value>(_ body: () async throws(Element) -> Value, cleanup: () async throws(Element) -> Void, combine: (Element, Element) -> Element) async throws(Element) -> Value {
        let primary = await Result { () async throws(Element) in try await body() }
        let closing = await Result { () async throws(Element) in try await cleanup() }
        return try reconcile(primary, cleanup: closing, combine: combine)
    }
}

extension AggregateError where Element == any Error {
    public static func withCleanup<Value>(_ body: () throws -> Value, cleanup: () throws -> Void) throws -> Value {
        try withCleanup(body, cleanup: cleanup) { first, second in Self(first: first, remaining: [second]) }
    }

    public static func withCleanup<Value>(_ body: () async throws -> Value, cleanup: () async throws -> Void) async throws -> Value {
        try await withCleanup(body, cleanup: cleanup) { first, second in Self(first: first, remaining: [second]) }
    }
}
