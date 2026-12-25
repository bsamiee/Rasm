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

@MainActor struct ReorderScope {
    struct Move {
        let edge: Edge
        let title: LocalizedStringResource
        let perform: () -> Void
    }

    let moves: (AnyHashable) -> [Move]
}

public struct ReorderButtons: View {
    private let id: AnyHashable

    @Environment(\.reorderScope) private var scope

    public init(_ id: some Hashable) { self.id = AnyHashable(id) }

    public var body: some View { ForEach(scope?.moves(id) ?? [], id: \.edge) { move in Button(move.title, action: move.perform) } }
}

private struct ReorderItem: ViewModifier {
    let id: AnyHashable
    let modifiers: EventModifiers

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.reorderScope) private var scope

    func body(content: Content) -> some View {
        ZStack(alignment: .leading) { content }.accessibilityActions(category: .edit) { ReorderButtons(id) }.onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat])
        { press in
            let edge = press.heldModifiers == modifiers ? press.key.edge(in: layoutDirection) : nil
            let move = edge.flatMap { edge in scope?.moves(id).first { $0.edge == edge } }
            move?.perform()
            return move == nil ? .ignored : .handled
        }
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

extension Collection where Element: Hashable & Sendable {
    func steps(for id: Element, along axis: Axis) -> [ReorderStep<Element, ReorderableSingleCollectionIdentifier>] {
        let (back, forward): ((Edge, LocalizedStringResource), (Edge, LocalizedStringResource)) =
            axis == .vertical ? ((.top, .moveUp), (.bottom, .moveDown)) : ((.leading, .moveBackward), (.trailing, .moveForward))
        return firstIndex(of: id).map { index in
            let previous = self[..<index].suffix(1).first.map { neighbor in
                ReorderStep(edge: back.0, title: back.1, destination: ReorderDifference<Element, ReorderableSingleCollectionIdentifier>.Destination(position: .before(neighbor)))
            }
            let later = self[index...].dropFirst()
            let next = later.first.map { _ in
                ReorderStep(
                    edge: forward.0, title: forward.1,
                    destination: ReorderDifference<Element, ReorderableSingleCollectionIdentifier>.Destination(position: later.dropFirst().first.map { .before($0) } ?? .end))
            }
            return [previous, next].compactMap(\.self)
        } ?? []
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

extension EnvironmentValues { @Entry var reorderScope: ReorderScope? }

extension View {
    public func reorderItem(_ id: some Hashable, modifiers: EventModifiers = .option) -> some View { modifier(ReorderItem(id: AnyHashable(id), modifiers: modifiers)) }

    public func reorders<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>(
        steps: @escaping (ItemID) -> [ReorderStep<ItemID, CollectionID>], move: @escaping ([ItemID], ReorderDifference<ItemID, CollectionID>.Destination) -> Void
    ) -> some View {
        environment(
            \.reorderScope,
            ReorderScope { id in (id.base as? ItemID).map { id in steps(id).map { step in ReorderScope.Move(edge: step.edge, title: step.title) { move([id], step.destination) } } } ?? [] })
    }

    public func reorders<Item: Identifiable>(
        _ items: some Collection<Item>, along axis: Axis = .vertical, isEnabled: Bool = true,
        move: @escaping ([Item.ID], ReorderDifference<Item.ID, ReorderableSingleCollectionIdentifier>.Destination) -> Void
    ) -> some View where Item.ID: Sendable {
        let ids = items.map(\.id)
        return reorders(steps: { (id: Item.ID) in isEnabled ? ids.steps(for: id, along: axis) : [] }, move: move).accessibilityElement(children: .contain).reorderContainer(
            for: Item.self, isEnabled: isEnabled
        ) { difference in move(difference.sources, difference.destination) }
    }
}
