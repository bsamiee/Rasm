internal import Appearance
public import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DataTable<Row: Identifiable & Sendable, Columns: TableColumnContent<Row, KeyPathComparator<Row>>>: View where Row.ID: Sendable {
    // --- [STATE]

    private let rows: [Row]
    @Binding private var selection: Set<Row.ID>
    @Binding private var sortOrder: [KeyPathComparator<Row>]
    private let onActivate: (@MainActor (Row.ID) -> Void)?
    private let columns: () -> Columns

    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive

    public init(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, onActivate: (@MainActor (Row.ID) -> Void)? = nil,
        @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns
    ) {
        self.rows = rows.sorted(using: sortOrder.wrappedValue)
        _selection = selection
        _sortOrder = sortOrder
        self.onActivate = onActivate
        self.columns = columns
    }

    // --- [BODY]

    public var body: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder, columns: columns).contextMenu(forSelectionType: Row.ID.self) { selected in
            activation(of: selected).map { open in Button(LocalizedStringResource("Open", bundle: .module), action: open) }
        } primaryAction: { selected in
            (appearsActive ? activation(of: selected) : nil)?()
        }.onChange(of: rows.map(\.id), initial: true) { _, ids in selection.formIntersection(ids) }.background(theme.colors.canvas)
    }

    private func activation(of selected: Set<Row.ID>) -> (@MainActor () -> Void)? {
        onActivate.flatMap { activate in rows.first { row in selected.contains(row.id) }.map { row in { activate(row.id) } } }
    }
}
