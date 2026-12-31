internal import Algorithms
public import CoreHID
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeldKeys<Press: Hashable & Sendable>: Sendable {
    private var usages: [Press: OrderedSet<HIDUsage>] = [:]
    private var down: [HIDUsage: (count: Int, ordinal: UInt64)] = [:]
    private var ordinal: UInt64 = 0

    public init() {}

    public mutating func replace(_ changes: [(press: Press, usages: [HIDUsage])]) -> [KeyboardReport.Change] {
        let requested = OrderedDictionary(changes.map { press, usages in (press, OrderedSet(usages.lazy.map(\.canonical))) }, uniquingKeysWith: { _, last in last })
        let contributions = requested.flatMap { press, next in
            let prior = usages[press] ?? []
            return prior.subtracting(next).map { ($0, -1) } + next.subtracting(prior).map { ($0, 1) }
        }
        requested.forEach { press, next in usages[press] = next.isEmpty ? nil : next }
        let differences = OrderedDictionary(contributions, uniquingKeysWith: +)
        let pressed = differences.keys.filter { down[$0] == nil }
        differences.forEach { usage, delta in
            switch down[usage] {
            case nil:
                ordinal += 1
                down[usage] = (delta, ordinal)
            case .some: down[usage]?.count += delta
            }
        }
        let released = differences.keys.filter { down[$0]?.count == 0 }
        return withdraw(released) + pressed.map(KeyboardReport.Change.pressed)
    }

    public mutating func replace(_ usages: [HIDUsage], for press: Press) -> [KeyboardReport.Change] { replace([(press, usages)]) }
    public mutating func release(_ press: Press) -> [KeyboardReport.Change] { replace([], for: press) }

    public mutating func releaseAll() -> [KeyboardReport.Change] {
        let released = withdraw(down.keys)
        self = Self()
        return released
    }

    private mutating func withdraw(_ keys: some Sequence<HIDUsage>) -> [KeyboardReport.Change] {
        let released = keys.compactMap { usage in down.removeValue(forKey: usage).map { (usage: usage, ordinal: $0.ordinal) } }
        return released.sorted { first, second in first.ordinal > second.ordinal }.map { .released($0.usage) }
    }
}
