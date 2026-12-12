internal import Algorithms
public import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DataTable<Row: Identifiable & Sendable, Columns: TableColumnContent<Row, KeyPathComparator<Row>>, Actions: View>: View where Row.ID: Sendable {
    private let rows: [Row]
    @Binding private var selection: Set<Row.ID>
    @Binding private var sortOrder: [KeyPathComparator<Row>]
    private let onActivate: (@MainActor (Row.ID) -> Void)?
    private let columns: () -> Columns
    private let actions: @MainActor (Set<Row.ID>) -> Actions

    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive

    public init(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, onActivate: (@MainActor (Row.ID) -> Void)? = nil,
        @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns, @ContentBuilder actions: @escaping @MainActor (Set<Row.ID>) -> Actions
    ) {
        self.rows = rows.uniqued(on: \.id)
        _selection = selection
        _sortOrder = sortOrder
        self.onActivate = onActivate
        self.columns = columns
        self.actions = actions
    }

    public init(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, onActivate: (@MainActor (Row.ID) -> Void)? = nil,
        @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns
    ) where Actions == EmptyView { self.init(rows, selection: selection, sortOrder: sortOrder, onActivate: onActivate, columns: columns) { _ in EmptyView() } }

    public var body: some View {
        let sorted = rows.sorted(using: sortOrder)
        let ids = Set(rows.map(\.id))

        Table(sorted, selection: $selection, sortOrder: $sortOrder, columns: columns).contextMenu(forSelectionType: Row.ID.self) { selected in
            let current = selected.intersection(ids)
            activation(in: sorted, for: current).map { open in Button(LocalizedStringResource("Open", bundle: .module), action: open) }
            actions(current)
        } primaryAction: { selected in
            (appearsActive ? activation(in: sorted, for: selected) : nil)?()
        }.onChange(of: ids, initial: true) { _, available in
            let retained = selection.intersection(available)
            (retained == selection ? nil : retained).map { selection = $0 }
        }.scrollContentBackground(.hidden).background(theme.colors.canvas)
    }

    private func activation(in sorted: [Row], for ids: Set<Row.ID>) -> (@MainActor () -> Void)? {
        onActivate.flatMap { activate in sorted.first { row in ids.contains(row.id) }.map { row in { @MainActor in activate(row.id) } } }
    }
}
