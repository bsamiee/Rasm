internal import Concurrency
internal import Dispatch

// --- [VALUES] --------------------------------------------------------------------------

let blockingCalls = DispatchConcurrentQueue(label: "Applications.calls")

// --- [OPERATIONS] ----------------------------------------------------------------------

@concurrent func blocking<Value: Sendable>(_ call: @Sendable () throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
    try ApplicationError.checkCancellation()
    return try await withTaskExecutorPreference(blockingCalls) { () throws(ApplicationError) in try call() }
}
