import Algorithms
import Observation
import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

@MainActor @Observable private final class SearchResultsViewport<ID: Hashable> {
    var visible: Set<ID> = []
}

public struct SearchResultsList<Group: Identifiable, Item: Identifiable, Header: View, Row: View, Field: View>: View {
    // --- [RESULTS]

    private struct RowID: Hashable {
        let group: Group.ID
        let item: Item.ID
    }

    private let sections: [(group: Group, rows: [Item])]
    private let eligible: OrderedDictionary<Item.ID, Group.ID>

    // --- [CONFIGURATION]

    private let activate: (Item.ID) -> Void
    private let header: (Group) -> Header
    private let row: (Item) -> Row
    private let field: Field
    private let visibleRowCount: Binding<Int>?

    @Binding private var selection: Item.ID?
    @State private var viewport = SearchResultsViewport<RowID>()

    public init(
        _ groups: [Group],
        items: (Group) -> [Item],
        selection: Binding<Item.ID?>,
        visibleRowCount: Binding<Int>? = nil,
        isSelectable: (Item) -> Bool = { _ in true },
        activate: @escaping (Item.ID) -> Void,
        @ViewBuilder field: () -> Field = { EmptyView() },
        @ViewBuilder header: @escaping (Group) -> Header,
        @ViewBuilder row: @escaping (Item) -> Row,
    ) {
        var seen = Set<Item.ID>()
        var eligible = OrderedDictionary<Item.ID, Group.ID>()
        sections = groups.uniqued(on: \.id).compactMap { group in
            let rows = items(group).filter { item in seen.insert(item.id).inserted }
            for item in rows where isSelectable(item) {
                eligible[item.id] = group.id
            }
            return rows.isEmpty ? nil : (group, rows)
        }
        self.eligible = eligible
        _selection = selection
        self.visibleRowCount = visibleRowCount
        self.activate = activate
        self.field = field()
        self.header = header
        self.row = row
    }

    // --- [ROWS]

    public var body: some View {
        VStack(spacing: 0) {
            routedField
            results
        }
    }

    private var results: some View {
        let target = selection.flatMap { item in eligible[item].map { RowID(group: $0, item: item) } }
        return ScrollViewReader { proxy in
            List(selection: $selection) {
                ForEach(sections, id: \.group.id) { section in
                    Section {
                        ForEach(section.rows) { item in
                            resultRow(item, in: section.group.id)
                        }
                    } header: {
                        header(section.group)
                    }
                }
            }
            .contextMenu(forSelectionType: Item.ID.self) { _ in
                EmptyView()
            } primaryAction: { selected in
                if let id = selected.first, eligible[id] != nil { activate(id) }
            }
            .onChange(of: target, initial: true) { _, target in
                if let target { proxy.scrollTo(target) }
            }
        }
        .onChange(of: target == nil ? selection : nil, initial: true) { _, invalid in
            if let invalid, selection == invalid { selection = nil }
        }
        .onChange(of: visibleRowCount.map { _ in visibleCount }, initial: true) { _, count in
            if let count { visibleRowCount?.wrappedValue = count }
        }
    }

    private var visibleCount: Int {
        viewport.visible.count { id in eligible[id.item] == id.group }
    }

    private func resultRow(_ item: Item, in group: Group.ID) -> some View {
        let id = RowID(group: group, item: item.id)
        return row(item)
            .id(id)
            .tag(id.item)
            .selectionDisabled(eligible[id.item] == nil)
            .onScrollVisibilityChange { isVisible in
                if isVisible { viewport.visible.insert(id) } else { viewport.visible.remove(id) }
            }
            .onDisappear { _ = viewport.visible.remove(id) }
    }

    // --- [KEYBOARD]

    private var routedField: some View {
        field.onKeyPress(keys: [.upArrow, .downArrow, .home, .end, .pageUp, .pageDown, .return]) { press in
            if press.key == .return {
                guard let selection, eligible[selection] != nil else { return .ignored }
                if press.phase == .down { activate(selection) }
                return .handled
            }
            guard press.modifiers.isDisjoint(with: [.shift, .command, .option, .control]) else { return .ignored }
            let next: Item.ID?
            switch press.key {
                case .home: next = eligible.keys.first
                case .end: next = eligible.keys.last
                default:
                    let offset =
                        switch press.key {
                            case .upArrow: -1
                            case .pageUp: -max(1, visibleCount)
                            case .pageDown: max(1, visibleCount)
                            default: 1
                        }
                    if let selection, let index = eligible.index(forKey: selection) {
                        let displacement = min(max(offset, -index), eligible.count - index - 1)
                        next = eligible.elements[index + displacement].key
                    } else {
                        next = offset < 0 ? eligible.keys.last : eligible.keys.first
                    }
            }
            guard let next else { return .ignored }
            if selection != next { selection = next }
            return .handled
        }
    }
}
