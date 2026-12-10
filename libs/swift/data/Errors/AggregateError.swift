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

extension AggregateError: ErrorFactFormattable {
    public func formattedFact() -> String? {
        let parts: [String] = errors.compactMap { element in formatErrorFact(element) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

extension AggregateError {
    public static func combine<each Value>(
        _ results: repeat Result<each Value, AggregateError<Element>>
    ) -> Result<(repeat each Value), AggregateError<Element>> {
        var errors: [Element] = []
        for case .failure(let error) in repeat each results { errors.append(contentsOf: error.errors) }
        return AggregateError(errors).map(Result.failure)
            ?? Result { () throws(AggregateError<Element>) in (repeat try (each results).get()) }
    }

    public static func traverse<Item, Value>(
        _ items: some Sequence<Item>,
        _ transform: (Item) -> Result<Value, AggregateError<Element>>,
    ) -> Result<[Value], AggregateError<Element>> {
        let split: (values: [Value], errors: [Element]) = items.reduce(into: ([], [])) { split, item in
            switch transform(item) {
                case .success(let value): split.values.append(value)
                case .failure(let error): split.errors.append(contentsOf: error.errors)
            }
        }
        return AggregateError(split.errors).map(Result.failure) ?? .success(split.values)
    }

    public static func lift<Success, Failure: Error>(_ result: Result<Success, Failure>, _ transform: (Failure) -> Element) -> Result<Success, Self> {
        result.mapError { error in Self(first: transform(error)) }
    }
}

extension AggregateError where Element: Error {
    public static func reconcile<Value>(
        _ primary: Result<Value, Element>,
        cleanup: Result<Void, Element>,
        combine: (Element, Element) -> Element,
    ) throws(Element) -> Value {
        switch (primary, cleanup) {
            case (.success(let value), .success): value
            case (.failure(let failure), .success), (.success, .failure(let failure)): throw failure
            case (.failure(let failure), .failure(let closing)): throw combine(failure, closing)
        }
    }

    public static func withCleanup<Value>(
        _ body: () throws(Element) -> Value,
        cleanup: () throws(Element) -> Void,
        combine: (Element, Element) -> Element,
    ) throws(Element) -> Value {
        let primary = Result { () throws(Element) in try body() }
        let closing = Result { () throws(Element) in try cleanup() }
        return try reconcile(primary, cleanup: closing, combine: combine)
    }

    public static func withCleanup<Value>(
        _ body: () async throws(Element) -> Value,
        cleanup: () async throws(Element) -> Void,
        combine: (Element, Element) -> Element,
    ) async throws(Element) -> Value {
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
