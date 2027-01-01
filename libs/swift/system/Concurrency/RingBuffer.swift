private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class RingBuffer<Element: Sendable & ~Copyable>: Sendable {
    private let slots: UniqueArray<Mutex<Element?>>
    private let head: Mutex<Int>
    private let tail: Mutex<Int>
    private let pending = Atomic<Int>(0)

    public init(capacity: Int) {
        let count = max(0, capacity)
        slots = UniqueArray(capacity: count) { storage in (0..<count).forEach { _ in storage.append(Mutex(nil)) } }
        head = Mutex(slots.startIndex)
        tail = Mutex(slots.startIndex)
    }

    public func write<Output: ~Copyable, Failure: Error>(_ body: (inout Element?) throws(Failure) -> Output) throws(Failure) -> Output? {
        var decision: Output?
        try advance(tail, unless: slots.count) { slot throws(Failure) in
            do throws(Failure) { decision = .some(try body(&slot)) } catch {
                slot = nil
                throw error
            }
            return slot == nil ? 0 : 1
        }
        return decision.take()
    }

    public func popFirst() -> Element? {
        var record: Element?
        advance(head, unless: 0) { slot in
            record = slot.take()
            return -1
        }
        return record.take()
    }

    private func advance<Failure: Error>(_ cursor: borrowing Mutex<Int>, unless limit: Int, _ access: (inout sending Element?) throws(Failure) -> sending Int) throws(Failure) {
        _ = try cursor.withLockIfAvailable { index throws(Failure) in
            let count = pending.load(ordering: .acquiring)
            switch try count == limit ? nil : slots[index].withLockIfAvailable(access) {
            case nil, 0?: break
            case let delta?:
                let next = slots.index(after: index)
                index = next == slots.endIndex ? slots.startIndex : next
                pending.wrappingAdd(delta, ordering: .releasing)
            }
        }
    }
}
