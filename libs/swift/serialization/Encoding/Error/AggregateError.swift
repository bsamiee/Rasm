// --- [TYPES] ---------------------------------------------------------------------------

public protocol AggregateError: DomainError {
    var errors: [Self] { get }

    static func aggregate(_ errors: [Self]) -> Self
}

extension AggregateError {
    public init?(_ failures: [Self?]) { self.init(constituents: failures.flatMap { $0?.constituents ?? [] }) }

    fileprivate init?(constituents: [Self]) {
        switch constituents.count {
        case 0: return nil
        case 1: self = constituents[0]
        default: self = .aggregate(constituents)
        }
    }

    fileprivate var constituents: [Self] {
        let failures = errors
        return failures.isEmpty ? [self] : failures
    }

    public func adding(_ others: [Self?]) -> Self { Self([self] + others) ?? self }

    public static func combine<each Value>(_ results: repeat Result<each Value, Self>) throws(Self) -> (repeat each Value) {
        var failures: [Self] = []
        for result in repeat each results { failures.append(contentsOf: result.failure?.constituents ?? []) }
        try Self(constituents: failures)?.raise()
        return (repeat try (each results).get())
    }

    public static func withCleanup<Value: ~Copyable>(_ body: () throws(Self) -> Value, cleanup: () throws(Self) -> Void) throws(Self) -> Value {
        let result = Result(catching: body)
        let finished = withTaskCancellationShield { Result(catching: cleanup) }
        return try result.joined(with: finished.failure)
    }

    public static func withCleanup<Value: ~Copyable>(_ body: () async throws(Self) -> Value, cleanup: () async throws(Self) -> Void) async throws(Self) -> Value {
        let result = await Result(catching: body)
        let finished = await withTaskCancellationShield { await Result(catching: cleanup) }
        return try result.joined(with: finished.failure)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence {
    public func mapCollectingErrors<Value, Failure: AggregateError>(_ transform: (Element) throws(Failure) -> Value) throws(Failure) -> [Value] {
        var failures: [Failure] = []
        let values = compactMap { element -> Value? in
            do throws(Failure) { return .some(try transform(element)) } catch {
                failures.append(contentsOf: error.constituents)
                return nil
            }
        }
        try Failure(constituents: failures)?.raise()
        return values
    }
}

extension Result where Success: ~Copyable {
    @_disfavoredOverload package consuming func joined<Cleanup: AggregateError & ClassifyingError>(with cleanup: Cleanup?) throws(any Error) -> Success {
        switch cleanup {
        case nil: try get()
        case let cleanup?: try mapError { Cleanup($0) }.joined(with: cleanup)
        }
    }

    package consuming func joined(with cleanup: Failure?) throws(Failure) -> Success where Failure: AggregateError {
        switch cleanup {
        case nil: return try get()
        case let cleanup?:
            switch consume self {
            case .success: throw cleanup
            case .failure(let body): throw body.adding([cleanup])
            }
        }
    }
}
