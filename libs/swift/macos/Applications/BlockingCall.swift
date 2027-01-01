internal import Concurrency
internal import Dispatch
internal import Encoding

// --- [VALUES] --------------------------------------------------------------------------

let blockingCalls = DispatchConcurrentQueue(label: #fileID)

// --- [OPERATIONS] ----------------------------------------------------------------------

@concurrent func blocking<Value: Sendable>(by deadline: ContinuousClock.Instant? = nil, _ call: @Sendable () throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
    try ApplicationError.checkDeadline(deadline)
    return try await withTaskExecutorPreference(blockingCalls) { () throws(ApplicationError) in
        try ApplicationError.checkDeadline(deadline)
        return try call()
    }
}

extension ApplicationError {
    static func checkDeadline<C: Clock>(_ deadline: C.Instant?, clock: C = ContinuousClock(), or failure: @autoclosure () -> Self = .deadlineExpired) throws(Self) {
        try checkCancellation()
        try require(deadline.map { clock.now < $0 } != false, failure())
    }
}
