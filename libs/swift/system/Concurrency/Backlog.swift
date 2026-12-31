private import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Backlog<Key: Hashable & Sendable, Element: Sendable>: Sendable {
    private struct State: Sendable {
        var pending: Pending<Key, Element>?
        var space: Deferred<Void, Never>?
    }

    private let limit: Int
    private let state: Mutex<State>

    init(capacity: Int = .max, limit: Int = .max) {
        self.limit = max(1, limit)
        state = Mutex(State(pending: Pending(capacity: capacity)))
    }

    @discardableResult func append(_ element: Element, for key: Key?) -> Deferred<Void, Never>? {
        let (displaced, space) = state.withLock { held in
            let displaced = held.pending?.append(element, for: key)
            held.space = held.pending?.unkeyed == limit ? Deferred() : nil
            return (displaced, held.space)
        }
        extendLifetime(displaced)
        return space
    }

    func cancel() {
        let (pending, space) = state.withLock { held in (held.pending.take(), held.space.take()) }
        space?.resolve()
        extendLifetime(pending)
    }

    func next<Arrivals: AsyncIteratorProtocol>(after arrivals: inout Arrivals, isolation actor: isolated (any Actor)? = #isolation) async throws(Arrivals.Failure) -> (missed: Int, element: Element)? {
        var ready = take()
        while ready == nil, case .some = try await arrivals.next(isolation: actor) { ready = take() }
        return ready ?? take()
    }

    private func take() -> (missed: Int, element: Element)? {
        let (next, space) = state.withLock { held -> ((missed: Int, key: Key?, element: Element)?, Deferred<Void, Never>?) in
            let next = Task.isCancelled ? nil : held.pending?.popFirst()
            return (next, next.flatMap { next in next.key == nil ? held.space.take() : nil })
        }
        space?.resolve()
        return next.map { missed, _, element in (missed, element) }
    }
}

private struct Pending<Key: Hashable & Sendable, Element: Sendable>: Sendable {
    private let capacity: Int
    private var head = 0
    private var slots: Deque<(missed: Int, record: (key: Key?, element: Element)?)> = []
    private var positions: [Key: Int] = [:]
    private(set) var unkeyed = 0

    init(capacity: Int) { self.capacity = max(1, capacity) }

    mutating func append(_ element: Element, for key: Key?) -> (key: Key?, element: Element)? {
        let isFull = key.map { key in positions[key] == nil && positions.count == capacity } == true
        let vacated = isFull ? positions.min { first, second in first.value &- head < second.value &- head }?.key : key
        let displaced = vacated.flatMap { key in positions.removeValue(forKey: key) }.flatMap { position in
            let index = position &- head
            slots[index].missed = Int(clamping: UInt(slots[index].missed) + (isFull ? 1 : 0))
            return slots[index].record.take()
        }
        insert((key, element), missed: 0)
        compact()
        return displaced
    }

    mutating func popFirst() -> (missed: Int, key: Key?, element: Element)? {
        slots.firstIndex { slot in slot.record != nil }.flatMap { index in
            let missed = slots[...index].reduce(0) { missed, slot in Int(clamping: UInt(missed) + UInt(slot.missed)) }
            let record = slots[index].record
            slots.removeFirst(index + 1)
            head &+= index + 1
            return record.map { key, element in
                switch key {
                case let key?: positions[key] = nil
                case nil: unkeyed -= 1
                }
                compact()
                return (missed, key, element)
            }
        }
    }

    private mutating func insert(_ record: (key: Key?, element: Element), missed: Int) {
        switch record.key {
        case let key?: positions[key] = head &+ slots.count
        case nil: unkeyed += 1
        }
        slots.append((missed, record))
    }

    private mutating func compact() {
        self =
            slots.count < 2 * (positions.count + unkeyed)
            ? self
            : slots.reduce(into: (missed: 0, dense: Self(capacity: capacity))) { folded, slot in
                folded.missed = Int(clamping: UInt(folded.missed) + UInt(slot.missed))
                slot.record.map { folded.dense.insert($0, missed: exchange(&folded.missed, with: 0)) }
            }.dense
    }
}
