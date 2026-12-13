internal import Synchronization

// --- [STATE] ---------------------------------------------------------------------------

private let nextPoolSerial = Atomic<UInt64>(1)

// --- [MODELS] --------------------------------------------------------------------------

public struct PoolHandle: Equatable, Hashable, Sendable {
    public let index: UInt32
    public let generation: UInt32
    public let pool: UInt64

    public init(index: UInt32, generation: UInt32, pool: UInt64) {
        self.index = index
        self.generation = generation
        self.pool = pool
    }
}

public struct HandlePoolConfiguration: Equatable, Sendable {
    public var capacity: Int

    public init(capacity: Int = Int(UInt32.max) - 1) { self.capacity = max(0, min(capacity, Int(UInt32.max) - 1)) }
}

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
    // --- [STATE]

    public let serial: UInt64
    public let capacity: Int
    private var slots = UniqueArray<PoolSlot<Value>>()
    private var freeHead: UInt32?
    private var activeCount = 0

    public var count: Int { activeCount }
    public var isEmpty: Bool { activeCount == 0 }

    public init(serial: UInt64? = nil, configuration: HandlePoolConfiguration = HandlePoolConfiguration()) {
        self.serial = serial ?? nextPoolSerial.wrappingAdd(1, ordering: .relaxed).oldValue
        capacity = configuration.capacity
    }

    // --- [QUERIES]

    public borrowing func contains(_ handle: PoolHandle) -> Bool {
        let index = Int(handle.index)
        return handle.pool == serial && index < slots.count && slots[index].generation == handle.generation && slots[index].isOccupied
    }

    public var handles: [PoolHandle] { (0..<slots.count).compactMap { index in slots[index].isOccupied ? PoolHandle(index: UInt32(index), generation: slots[index].generation, pool: serial) : nil } }

    public borrowing func read<Result: ~Copyable>(_ handle: PoolHandle, _ body: (borrowing Value) -> Result) throws(ContainerError) -> Result {
        let index = try slotIndex(for: handle)
        return switch slots[index].value {
        case .some(let value): body(value)
        case .none: throw ContainerError(.missingHandle(index: handle.index, generation: handle.generation))
        }
    }

    // --- [MUTATIONS]

    public mutating func insert(_ value: consuming Value) throws(ContainerError) -> PoolHandle {
        let handle = try reserve()
        slots[Int(handle.index)].value = consume value
        activeCount += 1
        return handle
    }

    public mutating func insert(_ make: (PoolHandle) throws(ContainerError) -> Value) throws(ContainerError) -> PoolHandle {
        let handle = try reserve()
        do throws(ContainerError) {
            let value = try make(handle)
            slots[Int(handle.index)].value = consume value
            activeCount += 1
            return handle
        } catch {
            vacate(index: handle.index)
            throw error
        }
    }

    public mutating func mutate<Result: ~Copyable>(_ handle: PoolHandle, _ body: (inout Value) -> Result) throws(ContainerError) -> Result {
        let index = try slotIndex(for: handle)
        return try mutateSlot(at: index, handle: handle, body)
    }

    public mutating func take(_ handle: PoolHandle) throws(ContainerError) -> Value {
        let index = try slotIndex(for: handle)
        let taken = slots[index].value.take()
        vacate(index: handle.index)
        activeCount -= 1
        return switch consume taken {
        case .some(let value): value
        case .none: throw ContainerError(.missingHandle(index: handle.index, generation: handle.generation))
        }
    }

    public mutating func remove(_ handle: PoolHandle) throws(ContainerError) { _ = try take(handle) }

    // --- [SLOTS]

    private borrowing func slotIndex(for handle: PoolHandle) throws(ContainerError) -> Int {
        let index = Int(handle.index)
        return switch handle.pool {
        case serial where index < slots.count && slots[index].generation == handle.generation && slots[index].isOccupied: index
        case serial: throw ContainerError(.missingHandle(index: handle.index, generation: handle.generation))
        case let actual: throw ContainerError(.mismatchedPool(expected: serial, actual: actual))
        }
    }

    private mutating func mutateSlot<Result: ~Copyable>(at index: Int, handle: PoolHandle, _ body: (inout Value) -> Result) throws(ContainerError) -> Result {
        switch slots[index].value.take() {
        case .some(var value):
            let output = body(&value)
            slots[index].value = consume value
            return output
        case .none: throw ContainerError(.missingHandle(index: handle.index, generation: handle.generation))
        }
    }

    private mutating func reserve() throws(ContainerError) -> PoolHandle {
        switch freeHead {
        case let reused?:
            let position = Int(reused)
            freeHead = slots[position].nextFree
            slots[position].nextFree = nil
            return PoolHandle(index: reused, generation: slots[position].generation, pool: serial)
        case nil where slots.count < capacity:
            let index = UInt32(slots.count)
            slots.append(PoolSlot())
            return PoolHandle(index: index, generation: 1, pool: serial)
        case nil: throw ContainerError(.capacityExhausted(limit: capacity))
        }
    }

    private mutating func vacate(index: UInt32) {
        let position = Int(index)
        slots[position].value = nil
        let nextGeneration = slots[position].generation &+ 1
        slots[position].generation = nextGeneration
        slots[position].nextFree = nextGeneration == .max ? nil : freeHead
        freeHead = nextGeneration == .max ? freeHead : index
    }
}

extension HandlePool: Sendable where Value: Sendable & ~Copyable {}
