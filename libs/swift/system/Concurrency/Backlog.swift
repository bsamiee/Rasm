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
    private var oldestKey = 0
    private var slots: Deque<(missed: Int, record: (key: Key?, element: Element)?)> = []
    private var positions: [Key: Int] = [:]
    private(set) var unkeyed = 0

    init(capacity: Int) { self.capacity = max(1, capacity) }

    mutating func append(_ element: Element, for key: Key?) -> (key: Key?, element: Element)? {
        let replacing = key.flatMap { positions.removeValue(forKey: $0) }
        let evict = key != nil && positions.count == capacity
        let index = evict ? slots[oldestKey...].firstIndex { $0.record?.key != nil } : replacing.map { $0 &- head }
        let displaced = index.flatMap { index in
            let record = slots[index].record.take()
            switch record?.key {
            case let key? where evict:
                oldestKey = index + 1
                positions[key] = nil
                slots[index].missed = Int(clamping: UInt(slots[index].missed) + 1)
            default: break
            }
            return record
        }
        insert((key, element), missed: 0)
        compact()
        return displaced
    }

    mutating func popFirst() -> (missed: Int, key: Key?, element: Element)? {
        var missed = 0
        while let slot = slots.popFirst() {
            head &+= 1
            oldestKey = max(0, oldestKey - 1)
            missed = Int(clamping: UInt(missed) + UInt(slot.missed))
            switch slot.record {
            case nil: continue
            case (let key, let element)?:
                switch key {
                case let key?: positions[key] = nil
                case nil: unkeyed -= 1
                }
                compact()
                return (missed, key, element)
            }
        }
        return nil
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
