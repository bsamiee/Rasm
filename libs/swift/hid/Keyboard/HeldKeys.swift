private import Algorithms
public import CoreHID
private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeldKeys<Press: Hashable & Sendable>: Sendable {
    private var contributions: [Press: OrderedSet<HIDUsage>] = [:]
    private var down: OrderedDictionary<HIDUsage, Int> = [:]

    public init() {}

    public mutating func replace(_ changes: [(press: Press, usages: [HIDUsage])]) -> [KeyboardReport.Change] {
        apply(OrderedDictionary(changes.lazy.map { ($0.press, $0.usages) }, uniquingKeysWith: { _, last in last }))
    }

    public mutating func replace(_ usages: [HIDUsage], for press: Press) -> [KeyboardReport.Change] { apply(CollectionOfOne((key: press, value: usages))) }
    public mutating func release(_ press: Press) -> [KeyboardReport.Change] { replace([], for: press) }

    public mutating func release(where predicate: (Press) -> Bool) -> [KeyboardReport.Change] {
        let presses = contributions.keys.filter(predicate)
        return apply(presses.lazy.map { (key: $0, value: []) })
    }

    public mutating func releaseAll() -> [KeyboardReport.Change] {
        defer { self = Self() }
        return down.keys.reversed().map(KeyboardReport.Change.released)
    }

    private mutating func apply(_ changes: some Sequence<(key: Press, value: [HIDUsage])>) -> [KeyboardReport.Change] {
        let updates = changes.compactMap { press, usages -> (press: Press, prior: OrderedSet<HIDUsage>, next: OrderedSet<HIDUsage>)? in
            let prior = contributions[press, default: []]
            let next = OrderedSet(usages.lazy.map(\.canonical))
            return prior.isEqualSet(to: next) ? nil : (press, prior, next)
        }
        let deltas = updates.lazy.flatMap { _, prior, next in
            let removed = prior.lazy.filter { !next.contains($0) }.map { ($0, -1) }
            let added = next.lazy.filter { !prior.contains($0) }.map { ($0, 1) }
            return chain(removed, added)
        }
        let start = down.count
        down.merge(deltas, uniquingKeysWith: +)
        updates.forEach { press, _, next in contributions[press] = next.isEmpty ? nil : next }
        let pressed = down.keys.dropFirst(start).map(KeyboardReport.Change.pressed)
        let released = down.elements.reversed().compactMap { key, count in count == 0 ? KeyboardReport.Change.released(key) : nil }
        down.removeAll { $0.value == 0 }
        return released + pressed
    }
}
