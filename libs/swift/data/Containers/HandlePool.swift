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
    public private(set) var count = 0
    private var values = UniqueArray<Value?>()
    private var generations: [UInt32] = []
    private var vacancies: [UInt32] = []

    public init(capacity: Int = .max) { self.capacity = min(max(0, capacity), Int(UInt32.max) + 1) }

    public var isEmpty: Bool { count == 0 }
    public var handles: [Handle] { values.indices.compactMap { index in values[index] != nil ? Handle(index: UInt32(index), generation: generations[index], pool: serial) : nil } }

    // --- [LOOKUPS]

    public borrowing func contains(_ handle: Handle) -> Bool { handle.pool == serial && generations[Int(handle.index)] == handle.generation }

    public borrowing func read<Result: ~Copyable>(_ handle: Handle, _ body: (borrowing Value) -> Result) throws(HandlePoolError) -> Result {
        let index = try slotIndex(for: handle)
        return switch values[index] {
        case .some(let value): body(value)
        case .none: throw missing(handle)
        }
    }

    // --- [MUTATIONS]

    public mutating func insert(_ value: consuming Value) throws(HandlePoolError) -> Handle {
        let handle = try reserve()
        values[Int(handle.index)] = consume value
        return handle
    }

    public mutating func insert(_ make: (Handle) throws(HandlePoolError) -> Value) throws(HandlePoolError) -> Handle {
        let handle = try reserve()
        do throws(HandlePoolError) {
            values[Int(handle.index)] = try make(handle)
            return handle
        } catch {
            vacate(index: handle.index)
            throw error
        }
    }

    public mutating func mutate<Result: ~Copyable>(_ handle: Handle, _ body: (inout Value) -> Result) throws(HandlePoolError) -> Result {
        let index = try slotIndex(for: handle)
        switch values[index].take() {
        case .some(var value):
            let output = body(&value)
            values[index] = consume value
            return output
        case .none: throw missing(handle)
        }
    }

    public mutating func take(_ handle: Handle) throws(HandlePoolError) -> Value {
        let index = try slotIndex(for: handle)
        switch values[index].take() {
        case .some(let value):
            vacate(index: handle.index)
            return value
        case .none: throw missing(handle)
        }
    }

    public mutating func remove(_ handle: Handle) throws(HandlePoolError) { _ = try take(handle) }

    // --- [SLOTS]

    private borrowing func slotIndex(for handle: Handle) throws(HandlePoolError) -> Int {
        switch contains(handle) {
        case true: Int(handle.index)
        case false where handle.pool == serial: throw missing(handle)
        case false: throw HandlePoolError.mismatchedPool(expected: serial, actual: handle.pool)
        }
    }

    private borrowing func missing(_ handle: Handle) -> HandlePoolError { HandlePoolError.missingHandle(index: handle.index, generation: handle.generation) }

    private mutating func reserve() throws(HandlePoolError) -> Handle {
        let index: UInt32
        switch vacancies.popLast() {
        case let vacated?: index = vacated
        case nil where values.count < capacity:
            index = UInt32(values.count)
            values.append(nil)
            generations.append(1)
        case nil: throw HandlePoolError.capacityExhausted(limit: capacity)
        }
        count += 1
        return Handle(index: index, generation: generations[Int(index)], pool: serial)
    }

    private mutating func vacate(index: UInt32) {
        count -= 1
        switch generations[Int(index)].addingReportingOverflow(1) {
        case (let generation, false):
            generations[Int(index)] = generation
            vacancies.append(index)
        case (let retired, true): generations[Int(index)] = retired
        }
    }
}

extension HandlePool: Sendable where Value: Sendable & ~Copyable {}
