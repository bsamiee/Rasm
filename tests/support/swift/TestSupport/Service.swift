// --- [TYPES] ---------------------------------------------------------------------------

public struct ServiceEndedEarly: Error {}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func withService<Ready: Sendable, Output: Sendable>(
    _ run: @escaping @Sendable (_ ready: @escaping @Sendable (Ready) -> Void) async throws -> Void, _ body: @escaping @Sendable (Ready) async throws -> Output
) async throws -> Output {
    try await withThrowingTaskGroup(of: Output?.self) { group in
        let (readiness, signal) = AsyncThrowingStream<Ready, any Error>.makeStream()
        group.addTask {
            do { try await run { value in signal.yield(value) } } catch {
                signal.finish(throwing: error)
                throw error
            }
            signal.finish(throwing: ServiceEndedEarly())
            return nil
        }
        group.addTask {
            var ready = readiness.makeAsyncIterator()
            return switch try await ready.next() {
            case let value?: try await body(value)
            case nil: throw CancellationError()
            }
        }
        let output = try await group.compactMap(\.self).first { _ in true }
        group.cancelAll()
        do { try await group.waitForAll() } catch is CancellationError {}
        return switch output {
        case let output?: output
        case nil: throw CancellationError()
        }
    }
}
