internal import Concurrency
private import Dispatch
private import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class AtomicCell<Value: BitwiseCopyable & Sendable>: Sendable {
    private let place: UInt

    init(_ value: Value) {
        let cell = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        unsafe cell.initialize(to: value)
        place = UInt(bitPattern: cell)
    }

    @unsafe private var storage: UnsafeMutablePointer<Value> { unsafe UnsafeMutablePointer(bitPattern: place).unsafelyUnwrapped }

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
    func cancel() {
        unsafe scheduling_request_cancellation(storage)
        extendLifetime(self)
    }

    @safe package static func stopping<Answer>(_ work: (UnsafePointer<UInt32>) throws(RenderingError) -> Answer) async throws(RenderingError) -> Answer {
        try RenderingError.checkCancellation()
        let signal = AtomicCell(0)
        return try await withTaskCancellationHandler { () async throws(RenderingError) in
            try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) { () throws(RenderingError) in
                try RenderingError.checkCancellation()
                return try signal.withValue { cell throws(RenderingError) in try unsafe work(UnsafePointer(cell)) }
            }
        } onCancel: {
            signal.cancel()
        }
    }
}

extension AtomicCell where Value == Double {
    package convenience init() { self.init(0) }

    package var progress: Double {
        defer { extendLifetime(self) }
        return unsafe scheduling_read_progress(storage)
    }
}
