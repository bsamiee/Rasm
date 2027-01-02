private import Algorithms
public import CoreGraphics
public import CoreHID
private import Foundation
private import HIDDevices
private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeldKeys<Press: Hashable & Sendable>: Sendable {
    private struct Contribution: Sendable {
        var usages: OrderedSet<HIDUsage>
        var accompanying: Set<HIDUsage> = []
        var expiry: Duration?
        var suppressed: [Press: Set<HIDUsage>] = [:]
        var latched: [Press] = []

        func holding(_ keys: OrderedSet<HIDUsage>) -> Self? {
            var next = self
            next.usages = keys
            return keys.isEmpty ? nil : next
        }

        func suppressing(_ owners: [Press: Set<HIDUsage>]) -> Self {
            var next = self
            next.suppressed = owners
            return next
        }

        func forgetting(_ owner: Press) -> Self {
            var next = self
            next.suppressed[owner] = nil
            return next
        }
    }

    private var contributions: OrderedDictionary<Press, Contribution> = [:]
    private var down = OrderedSet<HIDUsage>()
    private var sticky: OrderedDictionary<HIDUsage, Press> = [:]

    public init() {}

    public var deadline: Duration? { contributions.values.lazy.compactMap(\.expiry).min() }
    public var flags: CGEventFlags { flags(where: { _ in true }) }
    public var stickyFlags: CGEventFlags { CGEventFlags(sticky.keys.compactMap(Modifier.flags(for:))) }
    public var isEmpty: Bool { down.isEmpty }

    public func flags(where includes: (Press) -> Bool) -> CGEventFlags { CGEventFlags(contributions.elements.filter { includes($0.key) }.flatMap(\.value.usages).compactMap(Modifier.flags(for:))) }

    public func expires(_ press: Press) -> Bool { contributions[press]?.expiry != nil }

    // --- [CHANGES]

    public mutating func replace(_ changes: [(press: Press, usages: [HIDUsage])]) -> [KeyboardReport.Change] {
        changes.forEach { press, usages in hold(usages, for: press) }
        return settle()
    }

    public mutating func replace(
        _ usages: [HIDUsage], for press: Press, accompaniedBy modifiers: [HIDUsage] = [], until expiry: Duration? = nil, suppressing suppression: CGEventFlags = []
    ) -> [KeyboardReport.Change] {
        let latched = usages.isEmpty ? contributions[press]?.latched ?? [] : []
        let keys = usages.filter { Modifier.flags(for: $0) == nil && $0.usage != 0 }
        let freed = keys.isEmpty ? [] : releaseAccompanying(excluding: press)
        hold(modifiers + usages, for: press)
        contributions[press]?.accompanying = Set(keys.isEmpty ? [] : modifiers)
        contributions[press]?.expiry = expiry
        contributions[press]?.suppressed = [:]
        contributions[press]?.latched.append(contentsOf: keys.isEmpty ? [] : Array(exchange(&sticky, with: [:]).values))
        let masked = suppress(suppression, for: press)
        let changes = settle()
        return freed + masked + changes + latched.flatMap { replace([], for: $0) }
    }

    public mutating func strike(for press: Press, accompaniedBy modifiers: [HIDUsage] = [], suppressing suppression: CGEventFlags = []) -> [KeyboardReport.Change] {
        let freed = releaseAccompanying(excluding: press)
        contributions[press] = Contribution(usages: OrderedSet(modifiers.lazy.map(\.canonical)), latched: Array(exchange(&sticky, with: [:]).values))
        let masked = suppress(suppression, for: press)
        return freed + masked + settle()
    }

    public mutating func suppress(_ modifiers: CGEventFlags, for press: Press) -> [KeyboardReport.Change] {
        let mask = modifiers.intersection(.sideModifiers.union(.maskSecondaryFn))
        let blocked = contributions.elements.compactMap { owner, held -> (Press, Set<HIDUsage>)? in
            let keys = Set(held.usages.filter { key in Modifier.flags(for: key).map { !$0.isDisjoint(with: mask) } == true })
            return owner == press || keys.isEmpty ? nil : (owner, keys)
        }
        let captured = Dictionary(uniqueKeysWithValues: blocked)
        let existing = contributions[press]
        contributions[press] = captured.isEmpty ? existing : (existing ?? Contribution(usages: [])).suppressing(captured)
        return captured.isEmpty ? [] : settle()
    }

    public mutating func releaseAccompanying(excluding press: Press? = nil) -> [KeyboardReport.Change] {
        let owners = contributions.keys.filter { owner in owner != press && contributions[owner]?.accompanying.isEmpty == false }
        owners.forEach { owner in
            let modifiers = contributions[owner]?.accompanying ?? []
            contributions[owner]?.usages.subtract(modifiers)
            contributions[owner]?.accompanying = []
        }
        return owners.isEmpty ? [] : settle()
    }

    public mutating func latch(_ usages: [HIDUsage], _ change: StickyChange, for press: (HIDUsage) -> Press) -> [KeyboardReport.Change] {
        usages.lazy.map(\.canonical).flatMap { usage -> [KeyboardReport.Change] in
            switch (change, sticky.removeValue(forKey: usage)) {
            case (.on, let owner?):
                sticky[usage] = owner
                return []
            case (.on, nil), (.toggle, nil):
                let owner = press(usage)
                sticky[usage] = owner
                hold([usage], for: owner)
                return settle()
            case (.off, let owner?), (.toggle, let owner?): return replace([], for: owner)
            case (.off, nil): return []
            }
        }
    }

    public mutating func expire(at now: Duration) -> [KeyboardReport.Change] {
        let due = contributions.elements.compactMap { press, held in held.expiry.flatMap { $0 <= now ? (press: press, expiry: $0) : nil } }
        return due.sorted(using: KeyPathComparator(\.expiry)).flatMap { replace([], for: $0.press) }
    }

    public mutating func release(_ press: Press) -> [KeyboardReport.Change] { replace([], for: press) }

    public mutating func release(where predicate: (Press) -> Bool) -> [KeyboardReport.Change] {
        sticky = sticky.filter { !predicate($0.value) }
        let released = contributions.keys.filter(predicate)
        let latched = released.flatMap { contributions[$0]?.latched ?? [] }
        (released + latched).forEach { hold([], for: $0) }
        return settle()
    }

    public mutating func releaseAll() -> [KeyboardReport.Change] {
        defer { self = Self() }
        return down.reversed().map(KeyboardReport.Change.released)
    }

    private mutating func hold(_ usages: [HIDUsage], for press: Press) {
        let keys = OrderedSet(usages.lazy.filter { $0.usage != 0 }.map(\.canonical))
        contributions[press] = (contributions[press] ?? Contribution(usages: [])).holding(keys)
        contributions = keys.isEmpty ? contributions.mapValues { $0.forgetting(press) } : contributions
    }

    private mutating func settle() -> [KeyboardReport.Change] {
        let blocked = contributions.values.reduce(into: [Press: Set<HIDUsage>]()) { blocked, held in blocked.merge(held.suppressed) { $0.union($1) } }
        let next = OrderedSet(contributions.elements.flatMap { owner, held in held.usages.filter { key in blocked[owner]?.contains(key) != true } })
        let released = down.subtracting(next).reversed().map(KeyboardReport.Change.released)
        let pressed = next.subtracting(down).map(KeyboardReport.Change.pressed)
        down = down.intersection(next).union(next)
        return released + pressed
    }
}
