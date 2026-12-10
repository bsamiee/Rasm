internal import Appearance
public import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DataTable<Row: Identifiable & Sendable, Columns: TableColumnContent<Row, KeyPathComparator<Row>>>: View
where Row.ID: Hashable & Sendable {
    private let rows: [Row]
    private let selection: Binding<Set<Row.ID>>
    private let sortOrder: Binding<[KeyPathComparator<Row>]>
    private let onActivate: (@MainActor (Row.ID) -> Void)?
    private let columns: () -> Columns

    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive

    public init(
        _ rows: [Row],
        selection: Binding<Set<Row.ID>>,
        sortOrder: Binding<[KeyPathComparator<Row>]>,
        onActivate: (@MainActor (Row.ID) -> Void)? = nil,
        @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns,
    ) {
        self.rows = rows.sorted(using: sortOrder.wrappedValue)
        self.selection = selection
        self.sortOrder = sortOrder
        self.onActivate = onActivate
        self.columns = columns
    }

    public var body: some View {
        let table = Table(rows, selection: selection, sortOrder: sortOrder, columns: columns)
        Group {
            if let onActivate {
                table.contextMenu(forSelectionType: Row.ID.self) { selected in
                    if let target = rows.first(where: { row in selected.contains(row.id) }) {
                        Button(LocalizedStringResource("Open", bundle: .module)) { onActivate(target.id) }
                    }
                } primaryAction: { selected in
                    guard appearsActive, let target = rows.first(where: { row in selected.contains(row.id) }) else { return }
                    onActivate(target.id)
                }
            } else {
                table
            }
        }
        .onChange(of: rows.map(\.id), initial: true) { _, validIDs in
            let pruned = selection.wrappedValue.intersection(validIDs)
            if pruned != selection.wrappedValue { selection.wrappedValue = pruned }
        }
        .background(theme.colors.canvas)
    }
}
