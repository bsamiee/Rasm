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

        fileprivate var missing: HandlePoolError { .missingHandle(index: index, generation: generation) }
    }

    private let serial = nextPoolSerial.wrappingAdd(1, ordering: .relaxed).oldValue
    public let capacity: Int

    public private(set) var count = 0
    private var values = UniqueArray<Value?>()
    private var generations = UniqueArray<UInt32>()
    private var vacancies = UniqueArray<UInt32>()

    public init(capacity: Int = .max) { self.capacity = min(max(0, capacity), Int(UInt32.max) + 1) }

    public var isEmpty: Bool { count == 0 }
    public var handles: [Handle] { values.indices.compactMap { index in values[index] != nil ? handle(at: index) : nil } }

    // --- [LOOKUPS]

    public borrowing func contains(_ handle: Handle) -> Bool { (try? slotIndex(for: handle)) != nil }

    public borrowing func read<Result: ~Copyable>(_ handle: Handle, _ body: (borrowing Value) -> Result) throws(HandlePoolError) -> Result {
        let index = try slotIndex(for: handle)
        return switch values[index] {
        case let value?: body(value)
        case nil: throw handle.missing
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
            vacate(handle)
            throw error
        }
    }

    public mutating func mutate<Result: ~Copyable>(_ handle: Handle, _ body: (inout Value) -> Result) throws(HandlePoolError) -> Result {
        var value = try extract(handle)
        let output = body(&value)
        values[Int(handle.index)] = consume value
        return output
    }

    public mutating func take(_ handle: Handle) throws(HandlePoolError) -> Value {
        let value = try extract(handle)
        vacate(handle)
        return value
    }

    public mutating func remove(_ handle: Handle) throws(HandlePoolError) { _ = try take(handle) }

    // --- [SLOTS]

    private borrowing func handle(at index: Int) -> Handle { Handle(index: UInt32(index), generation: generations[index], pool: serial) }

    private borrowing func slotIndex(for handle: Handle) throws(HandlePoolError) -> Int {
        try HandlePoolError.require(handle.pool == serial, .mismatchedPool(expected: serial, actual: handle.pool))
        let index = Int(handle.index)
        try HandlePoolError.require(generations[index] == handle.generation, handle.missing)
        return index
    }

    private mutating func extract(_ handle: Handle) throws(HandlePoolError) -> Value {
        let index = try slotIndex(for: handle)
        return try HandlePoolError.require(values[index].take(), or: handle.missing)
    }

    private mutating func reserve() throws(HandlePoolError) -> Handle {
        let index: Int
        switch vacancies.popLast() {
        case let vacated?: index = Int(vacated)
        case nil:
            try HandlePoolError.require(values.count < capacity, .capacityExhausted(limit: capacity))
            index = values.count
            values.append(nil)
            generations.append(1)
        }
        count += 1
        return handle(at: index)
    }

    private mutating func vacate(_ handle: Handle) {
        count -= 1
        let generation = handle.generation &+ 1
        generations[Int(handle.index)] = generation
        switch generation {
        case 0: return
        default: vacancies.append(handle.index)
        }
    }
}

extension HandlePool: Sendable where Value: Sendable & ~Copyable {}

@CasePathable @DomainError public enum HandlePoolError: Hashable {
    case mismatchedPool(expected: UInt64, actual: UInt64)
    case missingHandle(index: UInt32, generation: UInt32)
    case capacityExhausted(limit: Int)
}
