internal import Concurrency

// --- [TYPES] ---------------------------------------------------------------------------

public struct ServiceEndedEarly: Error {}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func withService<Ready: Sendable, Output: Sendable>(
    _ run: @escaping @Sendable (_ ready: @escaping @Sendable (Ready) -> Void) async throws -> Void, _ body: @escaping @Sendable (Ready) async throws -> Output
) async throws -> Output {
    try await withThrowingTaskGroup(of: Output.self) { group in
        let ready = Deferred<Ready, Never>()
        group.addTask {
            try await run { value in ready.resolve(value) }
            try Task.checkCancellation()
            throw ServiceEndedEarly()
        }
        group.addTask { try await body(ready.value()) }
        let output = try await group.next()
        group.cancelAll()
        do { try await group.waitForAll() } catch is CancellationError {}
        return switch output {
        case let output?: output
        case nil: throw CancellationError()
        }
    }
}
