public import CasePaths

// --- [TYPES] ---------------------------------------------------------------------------

public protocol AggregateError: DomainError { static var aggregateCase: AnyCasePath<Self, [Self]> { get } }

extension AggregateError {
    public init?(_ failures: [Self?]) {
        let errors = failures.compactMap(\.self).flatMap(\.errors)
        switch errors.count {
        case 0: return nil
        case 1: self = errors[0]
        default: self = Self.aggregateCase.embed(errors)
        }
    }

    public var errors: [Self] { Self.aggregateCase.extract(from: self) ?? [self] }

    public func adding(_ others: [Self?]) -> Self { Self([self] + others) ?? self }

    public static func checkFailures(_ failures: [Self?]) throws(Self) { try Self(failures).map { failure throws(Self) in throw failure } }

    public static func combine<each Value>(_ results: repeat Result<each Value, Self>) throws(Self) -> (repeat each Value) {
        var failures: [Self?] = []
        for result in repeat each results { failures.append(result.failure) }
        try checkFailures(failures)
        return (repeat try (each results).get())
    }

    public static func withCleanup<Value>(_ body: () throws(Self) -> Value, cleanup: () throws(Self) -> Void) throws(Self) -> Value { try combine(Result(catching: body), Result(catching: cleanup)).0 }

    public static func withCleanup<Value>(_ body: () async throws(Self) -> Value, cleanup: () async throws(Self) -> Void) async throws(Self) -> Value {
        try await combine(Result(catching: body), withTaskCancellationShield { await Result(catching: cleanup) }).0
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence {
    public func mapCollectingErrors<Value, Failure: AggregateError>(_ transform: (Element) throws(Failure) -> Value) throws(Failure) -> [Value] {
        let results = map { element in Result { () throws(Failure) in try transform(element) } }
        try Failure.checkFailures(results.map(\.failure))
        return try results.map { result throws(Failure) in try result.get() }
    }
}

extension Result where Failure: AggregateError {
    fileprivate var failure: Failure? {
        switch self {
        case .success: nil
        case .failure(let error): error
        }
    }
}
