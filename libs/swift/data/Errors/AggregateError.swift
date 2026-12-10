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
