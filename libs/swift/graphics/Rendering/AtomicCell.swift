internal import Concurrency
package import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class AtomicCell<Value: AtomicRepresentable & Sendable>: Sendable {
    private let place: UInt

    package init(_ value: Value) {
        let cell = UnsafeMutablePointer<Atomic<Value>>.allocate(capacity: 1)
        unsafe cell.initialize(to: Atomic(value))
        place = UInt(bitPattern: cell)
    }

    @unsafe private var cell: UnsafeMutablePointer<Atomic<Value>> { unsafe UnsafeMutablePointer(bitPattern: place).unsafelyUnwrapped }

    @unsafe package var address: UnsafeMutablePointer<Value> { unsafe UnsafeMutableRawPointer(cell).assumingMemoryBound(to: Value.self) }

    deinit {
        unsafe cell.deinitialize(count: 1)
        unsafe cell.deallocate()
    }
}

extension AtomicCell where Value.AtomicRepresentation == UInt32.AtomicRepresentation {
    package var value: Value {
        get { unsafe cell.pointee.load(ordering: .relaxed) }
        set { unsafe cell.pointee.store(newValue, ordering: .relaxed) }
    }
}

extension AtomicCell where Value.AtomicRepresentation == UInt64.AtomicRepresentation {
    package var value: Value {
        get { unsafe cell.pointee.load(ordering: .relaxed) }
        set { unsafe cell.pointee.store(newValue, ordering: .relaxed) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AtomicCell where Value == UInt32 {
    @safe package static func stopping<Result>(_ work: (UnsafePointer<UInt32>) throws(RenderingError) -> Result) async throws(RenderingError) -> Result {
        try RenderingError.checkCancellation()
        let cancelled = AtomicCell(0)
        return try await withTaskCancellationHandler { () async throws(RenderingError) in
            try unsafe work(UnsafePointer(cancelled.address))
        } onCancel: {
            cancelled.value = 1
        }
    }
}
