internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SelectionModel<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: Set<ID>
    public private(set) var anchor: ID?
    public private(set) var focus: ID?
    public let count: ClosedRange<Int>

    public init(_ ids: some Collection<ID>, anchor: ID? = nil, focus: ID? = nil, count: ClosedRange<Int> = 0...Int.max) {
        let limits = max(0, count.lowerBound)...max(0, count.upperBound)
        self.ids = Set(ids.lazy.uniqued().prefix(limits.upperBound))
        self.count = limits
        let only = self.ids.count == 1 ? self.ids.first : nil
        self.anchor = anchor ?? only
        self.focus = focus ?? only
    }

    public init(count: ClosedRange<Int> = 0...Int.max) { self.init(EmptyCollection(), count: count) }

    init(_ selected: Set<ID>, in order: some Collection<ID>, anchor: ID?, focus: ID?, count: ClosedRange<Int>) {
        self.init(order.lazy.filter(selected.contains), anchor: anchor, focus: focus, count: count)
        ids = adding(order, to: ids, upTo: self.count.lowerBound)
        self.anchor = self.anchor.flatMap(ids.firstIndex(of:)).map { ids[$0] } ?? order.first(where: ids.contains)
        self.focus = self.focus.flatMap(order.firstIndex(of:)).map { order[$0] } ?? (ids.count == 1 ? ids.first : nil)
    }

    public mutating func select(_ id: ID, in order: some RandomAccessCollection<ID>, modifiers: EventModifiers = []) {
        let selected = ids.intersection(order)
        let target = count.upperBound > 0 ? order.firstIndex(of: id) : nil
        let start = count.upperBound > 1 && modifiers.contains(.shift) ? (anchor ?? focus).flatMap(order.firstIndex(of:)) : nil
        let isToggled = modifiers.contains(.command)
        let survivor = isToggled && anchor == id ? order.first { $0 != id && selected.contains($0) } : anchor
        let next: (selection: Set<ID>, anchor: ID?) =
            switch (target, start) {
            case (nil, _): (selected, anchor)
            case (let target?, let start?): (extended(isToggled ? selected : [], from: start, to: target, in: order), order[start])
            case (.some, nil) where isToggled && selected.contains(id): selected.count > count.lowerBound ? (selected.subtracting([id]), survivor) : (selected, anchor)
            case (.some, nil) where isToggled && count.upperBound > 1: selected.count < count.upperBound ? (selected.union([id]), id) : (selected, anchor)
            case (.some, nil): ([id], id)
            }
        self = Self(next.selection, in: order, anchor: next.anchor, focus: target.map { order[$0] } ?? focus, count: count)
    }

    public mutating func selectAll(in order: some Collection<ID>) {
        let all = Array(order.lazy.uniqued().prefix(count.upperBound))
        (ids, anchor, focus) = (Set(all), all.first, all.last)
    }

    public mutating func replace(with chosen: some Collection<ID>) {
        let next = Set(chosen.lazy.uniqued().prefix(count.upperBound))
        ids = next.count >= min(count.lowerBound, ids.count) ? next : ids
        anchor = anchor.flatMap(ids.firstIndex(of:)).map { ids[$0] } ?? chosen.first(where: ids.contains) ?? ids.first
    }

    mutating func replace(with chosen: Set<ID>, in order: some Collection<ID>) { self = Self(chosen, in: order, anchor: anchor, focus: focus, count: count) }

    public mutating func clear() { (ids, anchor) = count.lowerBound == 0 ? ([], nil) : (ids, anchor) }

    public mutating func keep(only order: some Collection<ID>) { self = Self(ids, in: order, anchor: anchor, focus: focus, count: count) }

    private func extended<Order: RandomAccessCollection<ID>>(_ kept: Set<ID>, from start: Order.Index, to target: Order.Index, in order: Order) -> Set<ID> {
        let range = order[min(start, target)...max(start, target)]
        return start <= target ? adding(range, to: kept, upTo: count.upperBound) : adding(range.reversed(), to: kept, upTo: count.upperBound)
    }

    private func adding(_ candidates: some Sequence<ID>, to kept: Set<ID>, upTo limit: Int) -> Set<ID> {
        kept.union(candidates.lazy.filter { !kept.contains($0) }.uniqued().prefix(max(0, limit - kept.count)))
    }
}
