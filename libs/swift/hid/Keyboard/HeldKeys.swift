internal import Algorithms
public import CoreHID
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeldKeys<Press: Hashable & Sendable>: Sendable {
    private var usages: [Press: [HIDUsage]] = [:]
    private var down: OrderedSet<HIDUsage> = []

    public init() {}

    public mutating func replace(_ changes: [(press: Press, usages: [HIDUsage])]) -> [KeyboardReport.Change] {
        let requested = changes.map { press, usages in (press: press, usages: usages.map(\.canonical)) }
        requested.forEach { press, next in usages[press] = next.isEmpty ? nil : next }
        let held = Set(usages.values.joined())
        let released = down.reversed().filter { usage in !held.contains(usage) }
        let pressed = requested.flatMap(\.usages).uniqued().filter { usage in held.contains(usage) && !down.contains(usage) }
        down.subtract(released)
        down.append(contentsOf: pressed)
        return released.map(KeyboardReport.Change.released) + pressed.map(KeyboardReport.Change.pressed)
    }

    public mutating func replace(_ usages: [HIDUsage], for press: Press) -> [KeyboardReport.Change] { replace([(press, usages)]) }

    public mutating func release(_ press: Press) -> [KeyboardReport.Change] { replace([], for: press) }

    public mutating func releaseAll() -> [KeyboardReport.Change] {
        let released = down.reversed().map(KeyboardReport.Change.released)
        self = Self()
        return released
    }
}
