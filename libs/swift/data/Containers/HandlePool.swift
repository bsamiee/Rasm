public import CasePaths
public import Encoding
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let nextPoolSerial = Atomic<UInt64>(1)

// --- [TYPES] ---------------------------------------------------------------------------

public struct HandlePool<Value: ~Copyable>: ~Copyable {
    public struct Handle: Hashable, Sendable {
        fileprivate let index: UInt32
        fileprivate let generation: UInt32
        fileprivate let pool: UInt64
    }

    private let serial = nextPoolSerial.wrappingAdd(1, ordering: .relaxed).oldValue
    public let capacity: Int

    private var storage = UniqueArray<Value>()
    private var slots = UniqueArray<(generation: UInt32, position: UInt32)>()
    private var order = UniqueArray<UInt32>()

    public init(capacity: Int = .max) { self.capacity = min(max(0, capacity), Int(UInt32.max) + 1) }

    private var retired: Int { slots.count - order.count }
    public var freeCapacity: Int { capacity - retired - count }
    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    public var handles: [Handle] { storage.indices.map { handle(at: $0) } }
    public var values: Span<Value> { storage.span }

    // --- [LOOKUPS] ---------------------------------------------------------------------

    public borrowing func contains(_ handle: Handle) -> Bool { position(of: handle).success != nil }

    private borrowing func position(of handle: Handle) -> Result<Int, HandlePoolError> {
        switch handle.pool {
        case serial:
            let slot = slots[Int(handle.index)]
            return slot.generation == handle.generation ? .success(Int(slot.position)) : .failure(.missingHandle(index: handle.index, generation: handle.generation))
        default: return .failure(.mismatchedPool(expected: serial, actual: handle.pool))
        }
    }

    public borrowing func read<Result: ~Copyable>(_ handle: Handle, _ body: (borrowing Value) -> Result) throws(HandlePoolError) -> Result { body(storage[try position(of: handle).get()]) }

    public borrowing func forEach<Failure: Error>(_ body: (Handle, borrowing Value) throws(Failure) -> Void) throws(Failure) {
        try storage.indices.forEach { position throws(Failure) in try body(handle(at: position), storage[position]) }
    }

    // --- [MUTATIONS] -------------------------------------------------------------------

    public mutating func reserveCapacity(_ minimumCapacity: Int) {
        let limit = min(max(0, minimumCapacity), capacity - retired)
        storage.reserveCapacity(limit)
        order.reserveCapacity(limit)
        slots.reserveCapacity(limit + retired)
    }

    public mutating func insert(_ value: consuming Value) throws(HandlePoolError) -> Handle {
        let handle = try reserve()
        storage.append(consume value)
        return handle
    }

    public mutating func insert(_ make: (Handle) throws(HandlePoolError) -> Value) throws(HandlePoolError) -> Handle {
        let handle = try reserve()
        do throws(HandlePoolError) {
            storage.append(try make(handle))
            return handle
        } catch {
            vacate(handle)
            throw error
        }
    }

    public mutating func mutate<Result: ~Copyable>(_ handle: Handle, _ body: (inout Value) -> Result) throws(HandlePoolError) -> Result {
        let position = try position(of: handle).get()
        return body(&storage[position])
    }

    public mutating func take(_ handle: Handle) throws(HandlePoolError) -> Value {
        let position = try position(of: handle).get()
        let tail = storage.removeLast()
        order.swapAt(position, count)
        slots[Int(order[position])].position = UInt32(position)
        vacate(handle)
        return position == count ? consume tail : exchange(&storage[position], with: consume tail)
    }

    public mutating func remove(_ handle: Handle) throws(HandlePoolError) { _ = try take(handle) }

    public mutating func takeAll() -> Self { exchange(&self, with: Self(capacity: capacity)) }

    // --- [SLOTS] -----------------------------------------------------------------------

    private borrowing func handle(at position: Int) -> Handle {
        let index = order[position]
        return Handle(index: index, generation: slots[Int(index)].generation, pool: serial)
    }

    private mutating func reserve() throws(HandlePoolError) -> Handle {
        switch count {
        case order.count:
            try HandlePoolError.require(slots.count < capacity, .capacityExhausted(limit: capacity))
            order.append(UInt32(slots.count))
            slots.append((1, UInt32(count)))
        default: slots[Int(order[count])].position = UInt32(count)
        }
        return handle(at: count)
    }

    private mutating func vacate(_ handle: Handle) {
        let generation = handle.generation &+ 1
        slots[Int(handle.index)].generation = generation
        switch generation {
        case .zero:
            order.swapAt(count, order.count - 1)
            order.removeLast()
        default: break
        }
    }
}

extension HandlePool: Sendable where Value: Sendable & ~Copyable {}

@CasePathable @DomainError public enum HandlePoolError: Hashable {
    case mismatchedPool(expected: UInt64, actual: UInt64)
    case missingHandle(index: UInt32, generation: UInt32)
    case capacityExhausted(limit: Int)
}
