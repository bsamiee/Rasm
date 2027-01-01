internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SelectionModel<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: Set<ID>
    public private(set) var anchor: ID?
    public private(set) var focus: ID?
    public let count: ClosedRange<Int>

    public init(anchor: ID? = nil, focus: ID? = nil, count: ClosedRange<Int> = 0...Int.max) { self.init(EmptyCollection<ID>(), anchor: anchor, focus: focus, count: count) }

    public init(_ ids: some Collection<ID>, anchor: ID? = nil, focus: ID? = nil, count: ClosedRange<Int> = 0...Int.max) {
        self.count = count.clamped(to: 0...Int.max)
        self.ids = Self.adding(ids, upTo: self.count.upperBound)
        self.anchor = anchor ?? (self.ids.isEmpty ? nil : ids.first)
        self.focus = focus ?? (self.ids.count == 1 ? self.ids.first : nil)
    }

    init(_ selected: Set<ID>, in order: some Collection<ID>, anchor: ID?, focus: ID?, count: ClosedRange<Int>) {
        switch selected.count {
        case 0...1: self.init(selected.filter(order.contains), anchor: anchor, focus: focus, count: count)
        default: self.init(order.lazy.filter(selected.contains), anchor: anchor, focus: focus, count: count)
        }
        ids = Self.adding(order, to: ids, upTo: self.count.lowerBound)
        self.anchor = self.anchor.flatMap { anchor in ids.contains(anchor) ? anchor : nil } ?? (ids.count <= 1 ? ids.first : order.first(where: ids.contains))
        self.focus = self.focus.flatMap { focus in order.contains(focus) ? focus : nil } ?? (ids.count == 1 ? ids.first : nil)
    }

    public mutating func select(_ id: ID, in order: some BidirectionalCollection<ID>, modifiers: EventModifiers = []) {
        let target = count.upperBound > 0 ? order.firstIndex(of: id) : nil
        let start = count.upperBound > 1 && modifiers.contains(.shift) ? (anchor ?? focus).flatMap(order.firstIndex(of:)) : nil
        let isToggled = modifiers.contains(.command)
        let selected = isToggled ? (ids.count <= 1 ? ids.filter(order.contains) : ids.intersection(order)) : ids
        let next: (selection: Set<ID>, anchor: ID?) =
            switch (target, start) {
            case (nil, _): (selected, anchor)
            case (let target?, let start?): (extended(isToggled ? selected : [], from: start, to: target, in: order), order[start])
            case (.some, nil) where isToggled && selected.contains(id): (selected.count > count.lowerBound ? selected.subtracting([id]) : selected, anchor)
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
        let next = Self(chosen, focus: focus, count: count)
        let held = anchor.flatMap { anchor in next.ids.contains(anchor) ? anchor : nil }
        (ids, anchor) = next.ids.count < count.lowerBound ? (ids, anchor) : (next.ids, held ?? next.anchor)
    }

    public mutating func clear() { (ids, anchor) = count.lowerBound == 0 ? ([], nil) : (ids, anchor) }
    public mutating func keep(only order: some Collection<ID>) { self = Self(ids, in: order, anchor: anchor, focus: focus, count: count) }

    private func extended<Order: BidirectionalCollection<ID>>(_ kept: Set<ID>, from start: Order.Index, to target: Order.Index, in order: Order) -> Set<ID> {
        let range = order[min(start, target)...max(start, target)]
        return start <= target ? Self.adding(range, to: kept, upTo: count.upperBound) : Self.adding(range.reversed(), to: kept, upTo: count.upperBound)
    }

    private static func adding(_ candidates: some Sequence<ID>, to kept: Set<ID> = [], upTo limit: Int) -> Set<ID> {
        switch limit {
        case ...kept.count: kept
        case .max: kept.union(candidates)
        default: kept.union(candidates.lazy.filter { !kept.contains($0) }.uniqued().prefix(limit - kept.count))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding {
    @MainActor func model<ID: Hashable & Sendable>(
        in order: some Collection<ID> & Sendable, anchor: Binding<ID?>, focus: Binding<ID?>, count: ClosedRange<Int> = 0...Int.max
    ) -> Binding<SelectionModel<ID>> where Value == Set<ID> {
        Binding<SelectionModel<ID>>(
            get: { SelectionModel(wrappedValue, in: order, anchor: anchor.wrappedValue, focus: focus.wrappedValue, count: count) },
            set: { model, transaction in
                self.transaction(transaction).commit(model.ids)
                switch wrappedValue {
                case model.ids:
                    anchor.transaction(transaction).commit(model.anchor)
                    focus.transaction(transaction).commit(model.focus)
                default: break
                }
            })
    }
}
