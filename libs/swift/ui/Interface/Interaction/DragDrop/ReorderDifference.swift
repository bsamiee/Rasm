internal import Algorithms
public import Foundation
internal import HashTreeCollections
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ReorderStep<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>: Equatable, Sendable {
    public let edge: Edge
    public let title: LocalizedStringResource
    public let destination: ReorderDifference<ItemID, CollectionID>.Destination
}

public struct ReorderButtons: View {
    private let item: AnyHashable

    @Environment(\.reorderScope) private var scope

    public init(_ id: some Hashable) { item = ReorderScope.identifier(id) }
    fileprivate init(item: AnyHashable) { self.item = item }

    public var body: some View {
        ForEach(scope?.moves(item) ?? [], id: \.edge) { move in Button(move.title) { [weak target = scope?.target, item, edge = move.edge] in target?.move(item, toward: edge) } }
    }
}

@MainActor private struct ReorderScope {
    struct Move {
        let edge: Edge
        let title: LocalizedStringResource
        let perform: @MainActor () -> Void
    }

    @MainActor final class Target {
        var moves: (@MainActor (AnyHashable) -> [Move])?

        @discardableResult func move(_ id: AnyHashable, toward edge: Edge) -> Bool {
            let move = moves?(id).first { move in move.edge == edge }
            move?.perform()
            return move != nil
        }
    }

    let target: Target
    let moves: @MainActor (AnyHashable) -> [Move]

    static func identifier<ID: Hashable>(_ id: ID) -> AnyHashable { AnyHashable(Tagged<ReorderScope, ID>(rawValue: id)) }
}

private struct ReorderScopeModifier: ViewModifier {
    let moves: @MainActor (AnyHashable) -> [ReorderScope.Move]

    @Environment(\.isEnabled) private var isEnabled

    @State private var target: ReorderScope.Target?

    func body(content: Content) -> some View {
        let scope = isEnabled ? target.map { ReorderScope(target: $0, moves: moves) } : nil
        target?.moves = scope?.moves
        return content.environment(\.reorderScope, scope).onAppear { target = target ?? ReorderScope.Target() }.onDisappear { target.take()?.moves = nil }
    }
}

private struct ReorderItem: ViewModifier {
    let item: AnyHashable
    let modifiers: EventModifiers

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.reorderScope) private var scope

    func body(content: Content) -> some View {
        ZStack(alignment: .leading) { content }.accessibilityActions(category: .edit) { ReorderButtons(item: item) }.onFieldKey(KeyEquivalent.arrows) { press in
            let edge = press.heldModifiers == modifiers ? press.key.edge(in: layoutDirection) : nil
            return edge.flatMap { edge in scope?.target.move(item, toward: edge) } == true
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RangeReplaceableCollection where Element: Identifiable {
    public func moving<CollectionID>(_ ids: [Element.ID], to destination: ReorderDifference<Element.ID, CollectionID>.Destination) -> Self? {
        let requested = Set(ids)
        let arrivals = filter { item in requested.contains(item.id) }
        return receiving(arrivals, at: destination.position, matching: requested)
    }

    func receiving<CollectionID>(
        _ arrivals: some Collection<Element>, at position: ReorderDifference<Element.ID, CollectionID>.Destination.Position, matching requested: Set<Element.ID>? = nil
    ) -> Self? {
        let ids = Set(arrivals.lazy.map(\.id))
        let complete = !ids.isEmpty && ids.count == arrivals.count && (requested ?? ids) == ids
        let kept = filter { item in !ids.contains(item.id) }
        let anchors = position == .end ? [kept.endIndex] : kept.indices.filter { index in position == .before(kept[index].id) }
        let index = complete && anchors.count == 1 ? anchors.first : nil
        return index.map { index in Self(chain(chain(kept[..<index], arrivals), kept[index...])) }
    }
}

extension Array where Element: Identifiable, Element.ID: Sendable {
    public func moving(_ ids: [Element.ID], to destination: ReorderDifference<Element.ID, Element.ID?>.Destination, children: WritableKeyPath<Element, Self?>) -> Self? {
        let outline = Outline(self) { item in item[keyPath: children] }
        let requested = Set(ids)
        let visible = outline.visible(expanded: Set(outline.ids).subtracting(requested))
        let arrivals = visible.filter { requested.contains($0.id) }
        let isKnown = outline.isComplete && requested.allSatisfy(outline.ids.contains)
        let isOpen = destination.collectionID.map { parent in !requested.contains(parent) && visible.contains { $0.id == parent && $0.isBranch } } ?? true
        let siblings = outline.children(of: destination.collectionID).compactMap { outline[$0] }
        return (isKnown && isOpen ? siblings.receiving(arrivals, at: destination.position) : nil).map { received in
            let moved = Set(arrivals.map(\.id))
            let touched = outline.includingAncestors(of: Set(arrivals.compactMap(\.parent) + [destination.collectionID].compacted()))
            func arranged(_ parent: Element.ID?, _ rebuilt: TreeDictionary<Element.ID, Element>) -> Self {
                (parent == destination.collectionID ? received : outline.children(of: parent).filter { !moved.contains($0) }.compactMap { outline[$0] }).map { row in rebuilt[row.id] ?? row.item }
            }
            let rebuilt = visible.reversed().lazy.filter { touched.contains($0.id) }.reduce(TreeDictionary<Element.ID, Element>()) { rebuilt, row in
                var item = row.item
                item[keyPath: children] = arranged(row.id, rebuilt)
                return rebuilt.merging(CollectionOfOne((row.id, item))) { _, updated in updated }
            }
            return arranged(nil, rebuilt)
        }
    }
}

extension OrderedDictionary where Value: RangeReplaceableCollection, Value.Element: Identifiable, Key: Sendable {
    public func moving(_ ids: [Value.Element.ID], to destination: ReorderDifference<Value.Element.ID, Key>.Destination) -> Self? {
        let requested = Set(ids)
        let arrivals = values.flatMap { items in items.filter { requested.contains($0.id) } }
        let received = self[destination.collectionID]?.receiving(arrivals, at: destination.position, matching: requested)
        return received.map { target in
            var updated = mapValues { items in items.contains { requested.contains($0.id) } ? items.filter { !requested.contains($0.id) } : items }
            updated[destination.collectionID] = target
            return updated
        }
    }
}

extension RandomAccessCollection where Element: Hashable & Sendable {
    func steps(for id: Element, along axis: Axis) -> [ReorderStep<Element, ReorderableSingleCollectionIdentifier>] {
        let (back, forward): ((Edge, LocalizedStringResource), (Edge, LocalizedStringResource)) =
            axis == .vertical ? ((.top, .moveUp), (.bottom, .moveDown)) : ((.leading, .moveBackward), (.trailing, .moveForward))
        return firstIndex(of: id).map { index in
            let previous = self[..<index].last.map { neighbor in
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

extension EnvironmentValues { @Entry fileprivate var reorderScope: ReorderScope? }

extension View {
    public func reorderItem(_ id: some Hashable, modifiers: EventModifiers = .option) -> some View { modifier(ReorderItem(item: ReorderScope.identifier(id), modifiers: modifiers)) }

    public func reorders<ItemID: Hashable & Sendable, CollectionID: Hashable & Sendable>(
        steps: @escaping (ItemID) -> [ReorderStep<ItemID, CollectionID>], move: @escaping ([ItemID], ReorderDifference<ItemID, CollectionID>.Destination) -> Void
    ) -> some View {
        modifier(
            ReorderScopeModifier { item in
                (item.base as? Tagged<ReorderScope, ItemID>).map { item in
                    steps(item.rawValue).map { step in ReorderScope.Move(edge: step.edge, title: step.title) { move([item.rawValue], step.destination) } }
                } ?? []
            })
    }

    public func reorders<Item: Identifiable>(
        _ items: some Collection<Item>, along axis: Axis = .vertical, isEnabled: Bool = true,
        move: @escaping ([Item.ID], ReorderDifference<Item.ID, ReorderableSingleCollectionIdentifier>.Destination) -> Void
    ) -> some View where Item.ID: Sendable {
        let ids = OrderedSet(items.lazy.map(\.id))
        return reorders(steps: { (id: Item.ID) in isEnabled ? ids.steps(for: id, along: axis) : [] }, move: move).accessibilityElement(children: .contain).reorderContainer(
            for: Item.self, isEnabled: isEnabled
        ) { difference in move(difference.sources, difference.destination) }
    }
}
