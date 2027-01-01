private import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Backlog<Key: Hashable & Sendable, Element: Sendable>: Sendable {
    private let arrival: AsyncStream<Void>.Continuation?
    private let pending: Mutex<Pending<Key, Element>?>

    init(capacity: Int = .max, limit: Int = .max, arrival: AsyncStream<Void>.Continuation? = nil) {
        self.arrival = arrival
        pending = Mutex(Pending(capacity: capacity, limit: limit))
    }

    @discardableResult func append(_ element: Element, for key: Key?) -> Deferred<Void, Never>? {
        let (displaced, wake, space) = pending.withLock { held in
            let wake = held?.isEmpty == true ? arrival : nil
            let displaced = held?.append(element, for: key)
            return (displaced, wake, held?.space)
        }
        wake?.yield()
        extendLifetime(displaced)
        return space
    }

    func cancel() {
        switch pending.withLock({ $0.take() }) {
        case nil: break
        case let retired?:
            arrival?.finish()
            retired.space?.resolve()
        }
    }

    func next<Arrivals: AsyncIteratorProtocol>(after arrivals: inout Arrivals, isolation actor: isolated (any Actor)? = #isolation) async throws(Arrivals.Failure) -> (missed: Int, element: Element)? {
        var ready = take()
        while ready == nil, !Task.isCancelled, case .some = try await arrivals.next(isolation: actor) { ready = take(afterWake: true) }
        return Task.isCancelled ? nil : ready ?? take()
    }

    private func take(afterWake: Bool = false) -> (missed: Int, element: Element)? {
        let (next, wake) = pending.withLock { held in
            let next = Task.isCancelled ? nil : held?.popFirst()
            return (next, afterWake && held?.isEmpty == false ? arrival : nil)
        }
        wake?.yield()
        next?.space?.resolve()
        extendLifetime(next?.key)
        return next.map { ($0.missed, $0.element) }
    }
}

private struct Pending<Key: Hashable & Sendable, Element: Sendable>: ~Copyable, Sendable {
    private let capacity: Int
    private let limit: Int
    private var head = 0
    private var oldestKey = 0
    private var slots = UniqueDeque<(missed: Int, record: (key: Key?, element: Element)?)>()
    private var positions: [Key: Int] = [:]
    private var unkeyed = 0
    private(set) var space: Deferred<Void, Never>?

    init(capacity: Int, limit: Int) {
        self.capacity = max(1, capacity)
        self.limit = max(1, limit)
    }

    var isEmpty: Bool { slots.isEmpty }

    mutating func append(_ element: Element, for key: Key?) -> (key: Key?, element: Element)? {
        switch key {
        case nil:
            slots.append((0, (nil, element)))
            unkeyed += 1
            space = unkeyed == limit ? Deferred() : space
            return nil
        case let key?: return append(element, replacing: key)
        }
    }

    private mutating func append(_ element: Element, replacing key: Key) -> (key: Key?, element: Element)? {
        let replacing = positions.removeValue(forKey: key)
        let evict = positions.count == capacity
        let index = evict ? slots.indices[oldestKey...].first { slots[$0].record?.key != nil } : replacing.map { $0 &- head }
        let displaced = index.flatMap { index in
            let record = slots[index].record.take()
            switch record?.key {
            case let key? where evict:
                oldestKey = index
                positions[key] = nil
                slots[index].missed = Int(clamping: UInt(slots[index].missed) + 1)
            default: break
            }
            return record
        }
        let missed = index == slots.count - 1 ? slots.removeLast().missed : 0
        positions[key] = head &+ slots.count
        slots.append((missed, (key, element)))
        compact()
        return displaced
    }

    mutating func popFirst() -> (missed: Int, key: Key?, element: Element, space: Deferred<Void, Never>?)? {
        removeFirst().map { record in
            switch record.key {
            case let key?: positions[key] = nil
            case nil: unkeyed -= 1
            }
            compact()
            return (record.missed, record.key, record.element, unkeyed < limit ? space.take() : nil)
        }
    }

    private mutating func removeFirst() -> (missed: Int, key: Key?, element: Element)? {
        var missed = 0
        while let slot = slots.popFirst() {
            head &+= 1
            oldestKey = max(0, oldestKey - 1)
            missed = Int(clamping: UInt(missed) + UInt(slot.missed))
            switch slot.record {
            case nil: continue
            case (let key, let element)?: return (missed, key, element)
            }
        }
        return nil
    }

    private mutating func compact() {
        let live = positions.count + unkeyed
        let end = slots.count - live >= live ? head &+ slots.count : head
        while head != end, let record = removeFirst() {
            switch record.key {
            case let key?: positions[key] = head &+ slots.count
            case nil: break
            }
            slots.append((record.missed, (record.key, record.element)))
        }
    }
}
