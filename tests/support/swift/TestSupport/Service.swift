// --- [TYPES] ---------------------------------------------------------------------------

public struct ServiceEndedEarly: Error { public init() {} }

// --- [OPERATIONS] ----------------------------------------------------------------------

public func withService<Ready: Sendable, Output>(
    _ run: @escaping @Sendable (_ ready: @escaping @Sendable (Ready) -> Void) async throws -> Void, _ body: (Ready) async throws -> Output
) async throws -> Output {
    try await withThrowingTaskGroup(of: Void.self) { group in
        let (readiness, signal) = AsyncThrowingStream<Ready, any Error>.makeStream()
        group.addTask {
            do { try await run { value in signal.yield(value) } } catch {
                signal.finish(throwing: error)
                throw error
            }
            signal.finish(throwing: ServiceEndedEarly())
        }
        let outcome = await Result {
            var ready = readiness.makeAsyncIterator()
            return switch try await ready.next(isolation: #isolation) {
            case let value?: try await body(value)
            case nil: throw CancellationError()
            }
        }
        group.cancelAll()
        do { try await group.waitForAll() } catch is CancellationError {}
        return try outcome.get()
    }
}
