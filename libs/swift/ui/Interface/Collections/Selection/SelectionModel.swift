internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SelectionModel<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: Set<ID>
    public private(set) var anchor: ID?
    public private(set) var focus: ID?
    public let count: ClosedRange<Int>

    public init(_ ids: some Collection<ID>, anchor: ID? = nil, focus: ID? = nil, count: ClosedRange<Int> = 0...Int.max) {
        self.ids = Set(ids.uniqued().prefix(count.upperBound))
        self.count = count
        let only = self.ids.count == 1 ? self.ids.first : nil
        self.anchor = anchor ?? only
        self.focus = focus ?? only
    }

    public init(count: ClosedRange<Int> = 0...Int.max) { self.init(EmptyCollection(), count: count) }

    public mutating func select(_ id: ID, in order: some RandomAccessCollection<ID>, modifiers: EventModifiers = []) {
        let target = order.firstIndex(of: id)
        let start = count.upperBound > 1 && modifiers.contains(.shift) ? (anchor ?? focus).flatMap(order.firstIndex(of:)) : nil
        let isToggled = modifiers.contains(.command)
        let survivor = anchor == id ? order.first { $0 != id && ids.contains($0) } : anchor
        let next: (ids: Set<ID>, anchor: ID?) =
            switch (target, start) {
            case (nil, _): (ids, anchor)
            case (let target?, let start?): (extended(isToggled ? ids : [], from: start, to: target, in: order), order[start])
            case (.some, nil) where isToggled && ids.contains(id): ids.count > count.lowerBound ? (ids.subtracting([id]), survivor) : (ids, anchor)
            case (.some, nil) where isToggled && count.upperBound > 1: ids.count < count.upperBound ? (ids.union([id]), id) : (ids, anchor)
            case (.some, nil): ([id], id)
            }
        (ids, anchor, focus) = (next.ids, next.anchor, target == nil ? focus : id)
    }

    public mutating func selectAll(in order: some Collection<ID>) {
        let all = Array(order.uniqued().prefix(count.upperBound))
        (ids, anchor, focus) = count.upperBound > 1 && all.count >= count.lowerBound ? (Set(all), all.first, all.last) : (ids, anchor, focus)
    }

    public mutating func replace(with chosen: some Collection<ID>) {
        let next = Set(chosen.uniqued().prefix(count.upperBound))
        ids = next.count >= count.lowerBound ? next : ids
        anchor = anchor.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
    }

    public mutating func clear() { (ids, anchor) = count.lowerBound == 0 ? ([], nil) : (ids, anchor) }

    public mutating func keep(only order: some Collection<ID>) {
        let available = Set(order)
        let kept = ids.intersection(available)
        let survivors = [anchor, focus].map { id in id.flatMap { available.contains($0) ? $0 : nil } }
        let fallback = (survivors[1] ?? survivors[0] ?? order.first).map { Set([$0]) } ?? []
        ids = kept.isEmpty && count.lowerBound > 0 ? fallback : kept
        let only = ids.count == 1 ? ids.first : nil
        (anchor, focus) = (survivors[0] ?? only, survivors[1] ?? only)
    }

    private func extended<Order: RandomAccessCollection<ID>>(_ kept: Set<ID>, from start: Order.Index, to target: Order.Index, in order: Order) -> Set<ID> {
        let range = start <= target ? Array(order[start...target]) : order[target...start].reversed()
        return kept.union(range.lazy.filter { !kept.contains($0) }.prefix(max(0, count.upperBound - kept.count)))
    }
}
