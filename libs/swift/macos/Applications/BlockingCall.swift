internal import Concurrency
internal import Dispatch
internal import Encoding

// --- [VALUES] --------------------------------------------------------------------------

let blockingCalls = DispatchConcurrentQueue(label: "Applications.calls")

// --- [OPERATIONS] ----------------------------------------------------------------------

@concurrent func blocking<Value: Sendable>(_ call: @Sendable () throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
    try ApplicationError.checkCancellation()
    return try await withTaskExecutorPreference(blockingCalls) { () throws(ApplicationError) in
        try ApplicationError.checkCancellation()
        return try call()
    }
}

extension ApplicationError {
    static func checkDeadline<C: Clock>(_ deadline: C.Instant?, clock: C = ContinuousClock()) throws(Self) {
        try checkCancellation()
        try require(deadline.map { clock.now < $0 } ?? true, .deadlineExpired)
    }
}
