internal import Concurrency
private import Dispatch
private import SchedulingLayout

private import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

package final class AtomicCell<Value: BitwiseCopyable & Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<ManagedBuffer<Value, Never>>

    package init(_ value: Value) { storage = OSAllocatedUnfairLock(uncheckedState: .create(minimumCapacity: 0) { _ in value }) }

    @safe func withValue<Answer, Failure: Error>(_ work: (UnsafeMutablePointer<Value>) throws(Failure) -> Answer) throws(Failure) -> Answer {
        let cell = storage.withLockUnchecked { $0 }
        return try unsafe cell.withUnsafeMutablePointerToHeader(work)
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

    package func cancel() { withValue { cell in unsafe scheduling_request_cancellation(cell) } }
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
            let samples = AsyncStream<Double>(unfolding: {
                do { try await Task.sleep(for: interval, clock: .suspending) } catch { return nil }
                return Task.isCancelled ? nil : share.progress
            })
            let answer: Answer
            do {
                async let _: Void = samples.forEach(progress)
                answer = try await work(share)
            }
            try RenderingError.checkCancellation()
            await progress(share.progress)
            try RenderingError.checkCancellation()
            return answer
        }
    }

    @safe package static func withProgress<Answer>(_ share: AtomicCell<Double>?, _ work: (UnsafeMutablePointer<Double>?) throws(RenderingError) -> Answer) throws(RenderingError) -> Answer {
        switch share {
        case let share?: try share.withValue { cell throws(RenderingError) in try unsafe work(cell) }
        case nil: try work(nil)
        }
    }

    private var progress: Double { withValue { cell in unsafe scheduling_read_progress(cell) } }
}
