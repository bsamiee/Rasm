internal import Dispatch
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

func withBlockingCallsMarked(_ body: (_ isCurrent: @escaping @Sendable () -> Bool) async throws -> Void) async rethrows {
    let key = DispatchSpecificKey<Bool>()
    blockingCalls.setSpecific(key: key, value: true)
    defer { blockingCalls.setSpecific(key: key, value: nil) }
    try await body { DispatchQueue.getSpecific(key: key) == true }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct BlockingCallTests {
    @Test func aBlockingCallRunsOnItsOwnQueueUnlessItsCallerLeft() async throws {
        try await withBlockingCallsMarked { isCurrent in
            let runsOnItsQueue = try await blocking(isCurrent)
            #expect(runsOnItsQueue)
            let left = Task {
                Task.cancelCurrent()
                return try await blocking(isCurrent)
            }
            await #expect(throws: ApplicationError.cancelled) { try await left.value }
        }
    }
}
