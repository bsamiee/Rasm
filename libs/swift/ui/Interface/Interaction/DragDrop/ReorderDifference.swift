internal import Algorithms
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ReorderStep<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>: Equatable, Sendable {
    public let edge: Edge
    public let title: LocalizedStringResource
    public let destination: ReorderDifference<ItemID, CollectionID>.Destination
}

@MemberwiseInit(.public) public struct ReorderActions<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>: View {
    @Init(.public, label: "_") private let steps: () -> [ReorderStep<ItemID, CollectionID>]
    @Init(.public) private let move: (ReorderDifference<ItemID, CollectionID>.Destination) -> Void

    public var body: some View { ForEach(steps(), id: \.edge) { step in Button(step.title) { move(step.destination) } } }
}

private struct ReorderKeys<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>: ViewModifier {
    let modifiers: EventModifiers
    let steps: () -> [ReorderStep<ItemID, CollectionID>]
    let move: (ReorderDifference<ItemID, CollectionID>.Destination) -> Void
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            let edge = press.heldModifiers == modifiers ? press.key.edge(in: layoutDirection) : nil
            return edge.flatMap { edge in steps().first { $0.edge == edge } }.map { step in
                move(step.destination)
                return .handled
            } ?? .ignored
        }.accessibilityActions { ReorderActions(steps, move: move) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RangeReplaceableCollection where Element: Identifiable {
    public func moving<CollectionID>(_ ids: [Element.ID], to destination: ReorderDifference<Element.ID, CollectionID>.Destination) -> Self? {
        let requested = Set(ids)
        let arrivals = filter { item in requested.contains(item.id) }
        return arrivals.isEmpty || arrivals.count != requested.count ? nil : receiving(arrivals, at: destination.position)
    }

    func receiving<CollectionID>(_ arrivals: some Collection<Element>, at position: ReorderDifference<Element.ID, CollectionID>.Destination.Position) -> Self? {
        let ids = Set(arrivals.map(\.id))
        let kept = filter { item in !ids.contains(item.id) }
        let index =
            switch position {
            case .before(let anchor): kept.firstIndex { item in item.id == anchor }
            case .end: kept.endIndex
            }
        return index.map { index in Self(chain(chain(kept[..<index], arrivals), kept[index...])) }
    }
}

extension Array where Element: Identifiable, Element.ID: Sendable {
    public func moving(_ ids: [Element.ID], to destination: ReorderDifference<Element.ID, Element.ID?>.Destination, children: WritableKeyPath<Element, Self?>) -> Self? {
        let outline = Outline(self) { item in item[keyPath: children] }
        let requested = Set(ids)
        let carried = outline.rows.reduce(into: Set<Element.ID>()) { carried, row in carried.formUnion(requested.contains(row.id) || row.parent.map(carried.contains) == true ? [row.id] : []) }
        let arrivals = outline.rows.filter { row in requested.contains(row.id) && row.parent.map(carried.contains) != true }
        let isKnown = outline.isComplete && !requested.isEmpty && requested.allSatisfy { outline[$0] != nil }
        let isOpen = destination.collectionID.map { parent in outline[parent]?.isBranch == true && !carried.contains(parent) } ?? true
        let siblings = outline.children(of: destination.collectionID).compactMap { outline[$0] }
        return (isKnown && isOpen ? siblings.receiving(arrivals, at: destination.position) : nil).map { received in
            let moved = Set(arrivals.map(\.id))
            let touched = outline.includingAncestors(of: Set(arrivals.compactMap(\.parent) + [destination.collectionID].compacted()))
            let arranged = { (parent: Element.ID?, rebuilt: [Element.ID: Element]) in
                (parent == destination.collectionID ? received : outline.children(of: parent).filter { !moved.contains($0) }.compactMap { outline[$0] }).map { row in rebuilt[row.id] ?? row.item }
            }
            return arranged(
                nil,
                outline.rows.reversed().filter { touched.contains($0.id) }.reduce(into: [:]) { rebuilt, row in
                    var item = row.item
                    item[keyPath: children] = arranged(row.id, rebuilt)
                    rebuilt[row.id] = item
                })
        }
    }
}

extension OrderedDictionary where Value: RangeReplaceableCollection, Value.Element: Identifiable, Key: Sendable {
    public func moving(_ ids: [Value.Element.ID], to destination: ReorderDifference<Value.Element.ID, Key>.Destination) -> Self? {
        let requested = Set(ids)
        let arrivals = values.flatMap { items in items.filter { requested.contains($0.id) } }
        let received = arrivals.isEmpty || arrivals.count != requested.count ? nil : self[destination.collectionID]?.receiving(arrivals, at: destination.position)
        return received.map { target in
            var updated = mapValues { items in items.filter { !requested.contains($0.id) } }
            updated[destination.collectionID] = target
            return updated
        }
    }
}

extension KeyEquivalent {
    fileprivate func edge(in layoutDirection: LayoutDirection) -> Edge? {
        switch (self, layoutDirection) {
        case (.upArrow, _): .top
        case (.downArrow, _): .bottom
        case (.leftArrow, .leftToRight), (.rightArrow, .rightToLeft): .leading
        case (.rightArrow, .leftToRight), (.leftArrow, .rightToLeft): .trailing
        default: nil
        }
    }
}

extension View {
    public func reorderActions<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>(
        _ steps: @escaping () -> [ReorderStep<ItemID, CollectionID>], modifiers: EventModifiers = .option, move: @escaping (ReorderDifference<ItemID, CollectionID>.Destination) -> Void
    ) -> some View { modifier(ReorderKeys(modifiers: modifiers, steps: steps, move: move)) }
}
