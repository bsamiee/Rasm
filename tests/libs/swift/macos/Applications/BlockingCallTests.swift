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
    @Test @MainActor func noWorkStartsAfterCancellationOrExpiry() async throws(any Error) {
        let entered = Recorded<Int>()
        let result = try await blocking { () throws(ApplicationError) in
            entered.append(1)
            return 42
        }
        #expect(result == 42)
        let left = Task {
            Task.cancelCurrent()
            try await blocking { () throws(ApplicationError) in entered.append(2) }
        }
        await #expect(throws: ApplicationError.cancelled) { try await left.value }
        await #expect(throws: ApplicationError.deadlineExpired) { try await blocking(by: .now) { entered.append(3) } }
        #expect(entered.elements == [1])
    }
}
