internal import Concurrency
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct ServiceEndedEarly: Error {}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func withService<Ready: Sendable, Output: Sendable>(
    sourceLocation: SourceLocation = #Testing::sourceLocation, _ run: @escaping @Sendable (_ ready: @escaping @Sendable (Ready) -> Void) async throws -> Void,
    _ body: @escaping @Sendable (Ready) async throws -> Output
) async throws -> Output {
    try await withThrowingTaskGroup(of: Output?.self) { group in
        let ready = Deferred<Ready, Never>()
        group.addTask {
            do {
                try Task.checkCancellation()
                try await run { value in ready.resolve(value) }
                try Task.checkCancellation()
                throw ServiceEndedEarly()
            } catch is CancellationError where Task.isCancelled { return nil }
        }
        group.addTask {
            do {
                let endpoint = try await ready.value()
                try Task.checkCancellation()
                return try await body(endpoint)
            } catch is CancellationError where Task.isCancelled { return nil }
        }
        let first = await group.nextResult() ?? .failure(CancellationError())
        group.cancelAll()
        let output = try await first.get(sourceLocation: sourceLocation) { try await group.waitForAll() }
        try Task.checkCancellation()
        return switch output {
        case let value?: value
        case nil: throw CancellationError()
        }
    }
}
