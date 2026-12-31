private import AsyncAlgorithms
internal import Concurrency
private import Dispatch
private import SchedulingLayout

private import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class AtomicCell<Value: BitwiseCopyable & Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<UnsafeMutablePointer<Value>>

    package init(_ value: Value) {
        let cell = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        unsafe cell.initialize(to: value)
        unsafe storage = OSAllocatedUnfairLock(uncheckedState: cell)
    }

    deinit {
        unsafe storage.withLock { cell in
            unsafe cell.deinitialize(count: 1)
            unsafe cell.deallocate()
        }
    }

    @safe func withValue<Answer>(_ work: (UnsafeMutablePointer<Value>) throws(RenderingError) -> Answer) throws(RenderingError) -> Answer {
        defer { extendLifetime(self) }
        return try unsafe work(storage.withLockUnchecked { unsafe $0 })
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

    package func cancel() { unsafe storage.withLock { cell in unsafe scheduling_request_cancellation(cell) } }
}

extension AtomicCell where Value == Double {
    package static func reporting<Answer>(
        _ progress: (@Sendable (Double) async -> Void)?, every interval: Duration, _ work: (AtomicCell<Double>?) async throws(RenderingError) -> Answer
    ) async throws(RenderingError) -> Answer {
        switch progress {
        case nil: return try await work(nil)
        case let progress?:
            try RenderingError.require(interval > .zero, .parameters)
            let share = Self(0)
            async let _: Void = AsyncTimerSequence(interval: interval, clock: .continuous).forEach { _ in await progress(share.progress) }
            return try await work(share)
        }
    }

    @safe package static func withProgress<Answer>(_ share: AtomicCell<Double>?, _ work: (UnsafeMutablePointer<Double>?) throws(RenderingError) -> Answer) throws(RenderingError) -> Answer {
        switch share {
        case let share?: return try share.withValue { cell throws(RenderingError) in try unsafe work(cell) }
        case nil: return try work(nil)
        }
    }

    private var progress: Double { unsafe storage.withLock { cell in unsafe scheduling_read_progress(cell) } }
}
