internal import Synchronization

// --- [STATE] ---------------------------------------------------------------------------

private let nextPoolSerial = Atomic<UInt64>(1)

// --- [MODELS] --------------------------------------------------------------------------

private struct PoolSlot<Value: ~Copyable>: ~Copyable {
    var generation: UInt32 = 1
    var nextFree: UInt32?
    var value: Value?

    var isOccupied: Bool {
        switch value {
        case .some: true
        case .none: false
        }
    }
}

extension PoolSlot: Sendable where Value: Sendable & ~Copyable {}

public struct HandlePool<Value: ~Copyable>: ~Copyable {
    public struct Handle: Hashable, Sendable {
        fileprivate let index: UInt32
        fileprivate let generation: UInt32
        fileprivate let pool: UInt64
    }

    // --- [STATE]

    private let serial = nextPoolSerial.wrappingAdd(1, ordering: .relaxed).oldValue
    public let capacity: Int
    private var slots = UniqueArray<PoolSlot<Value>>()
    private var freeHead: UInt32?
    private var occupiedCount = 0

    public var count: Int { occupiedCount }
    public var isEmpty: Bool { occupiedCount == 0 }

    public init(capacity: Int = Int(UInt32.max) - 1) { self.capacity = min(max(0, capacity), Int(UInt32.max) - 1) }

    // --- [QUERIES]

    public borrowing func contains(_ handle: Handle) -> Bool {
        let index = Int(handle.index)
        return handle.pool == serial && index < slots.count && slots[index].generation == handle.generation && slots[index].isOccupied
    }

    public var handles: [Handle] { slots.indices.compactMap { index in slots[index].isOccupied ? Handle(index: UInt32(index), generation: slots[index].generation, pool: serial) : nil } }

    public borrowing func read<Result: ~Copyable>(_ handle: Handle, _ body: (borrowing Value) -> Result) throws(HandlePoolError) -> Result {
        let index = try slotIndex(for: handle)
        return switch slots[index].value {
        case .some(let value): body(value)
        case .none: throw missing(handle)
        }
    }

    // --- [MUTATIONS]

    public mutating func insert(_ value: consuming Value) throws(HandlePoolError) -> Handle {
        let handle = try reserve()
        slots[Int(handle.index)].value = consume value
        return handle
    }

    public mutating func insert(_ make: (Handle) throws(HandlePoolError) -> Value) throws(HandlePoolError) -> Handle {
        let handle = try reserve()
        do throws(HandlePoolError) {
            slots[Int(handle.index)].value = try make(handle)
            return handle
        } catch {
            vacate(index: handle.index)
            throw error
        }
    }

    public mutating func mutate<Result: ~Copyable>(_ handle: Handle, _ body: (inout Value) -> Result) throws(HandlePoolError) -> Result {
        let index = try slotIndex(for: handle)
        switch slots[index].value.take() {
        case .some(var value):
            let output = body(&value)
            slots[index].value = consume value
            return output
        case .none: throw missing(handle)
        }
    }

    public mutating func take(_ handle: Handle) throws(HandlePoolError) -> Value {
        let index = try slotIndex(for: handle)
        switch slots[index].value.take() {
        case .some(let value):
            vacate(index: handle.index)
            return value
        case .none: throw missing(handle)
        }
    }

    public mutating func remove(_ handle: Handle) throws(HandlePoolError) { _ = try take(handle) }

    // --- [SLOTS]

    private borrowing func slotIndex(for handle: Handle) throws(HandlePoolError) -> Int {
        switch handle.pool {
        case serial where contains(handle): Int(handle.index)
        case serial: throw missing(handle)
        case let actual: throw HandlePoolError(.mismatchedPool(expected: serial, actual: actual))
        }
    }

    private borrowing func missing(_ handle: Handle) -> HandlePoolError { HandlePoolError(.missingHandle(index: handle.index, generation: handle.generation)) }

    private mutating func reserve() throws(HandlePoolError) -> Handle {
        let index: UInt32
        switch freeHead {
        case let reused?:
            index = reused
            freeHead = slots[Int(reused)].nextFree
        case nil where slots.count < capacity:
            index = UInt32(slots.count)
            slots.append(PoolSlot())
        case nil: throw HandlePoolError(.capacityExhausted(limit: capacity))
        }
        occupiedCount += 1
        return Handle(index: index, generation: slots[Int(index)].generation, pool: serial)
    }

    private mutating func vacate(index: UInt32) {
        occupiedCount -= 1
        let position = Int(index)
        let nextGeneration = slots[position].generation &+ 1
        slots[position].generation = nextGeneration
        slots[position].nextFree = nextGeneration == .max ? nil : freeHead
        freeHead = nextGeneration == .max ? freeHead : index
    }
}

extension HandlePool: Sendable where Value: Sendable & ~Copyable {}
