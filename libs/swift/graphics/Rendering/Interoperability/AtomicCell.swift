internal import Concurrency
private import Dispatch
private import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class AtomicCell<Value: BitwiseCopyable & Sendable>: Sendable {
    private nonisolated(unsafe) let storage: UnsafeMutablePointer<Value>

    package init(_ value: Value) {
        storage = .allocate(capacity: 1)
        unsafe storage.initialize(to: value)
    }

    deinit {
        unsafe storage.deinitialize(count: 1)
        unsafe storage.deallocate()
    }

    @safe package func withValue<Answer>(_ work: (UnsafeMutablePointer<Value>) throws(RenderingError) -> Answer) throws(RenderingError) -> Answer {
        defer { extendLifetime(self) }
        return try unsafe work(storage)
    }
}

extension AtomicCell where Value == UInt32 {
    @safe package static func stopping<Answer>(signal: AtomicCell<UInt32> = .init(0), _ work: (UnsafePointer<UInt32>) throws(RenderingError) -> Answer) async throws(RenderingError) -> Answer {
        try RenderingError.checkCancellation()
        return try await withTaskCancellationHandler { () async throws(RenderingError) in
            try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) { () throws(RenderingError) in
                try RenderingError.checkCancellation()
                return try signal.withValue { cell throws(RenderingError) in try unsafe work(UnsafePointer(cell)) }
            }
        } onCancel: {
            signal.cancel()
        }
    }

    package func cancel() {
        unsafe scheduling_request_cancellation(storage)
        extendLifetime(self)
    }
}

extension AtomicCell where Value == Double {
    package convenience init() { self.init(0) }

    package var progress: Double {
        defer { extendLifetime(self) }
        return unsafe scheduling_read_progress(storage)
    }
}
