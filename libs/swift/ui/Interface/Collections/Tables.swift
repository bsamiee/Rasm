public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct DataTable<Row: Identifiable, Columns: TableColumnContent, EmptyContent: View>: View
where Columns.TableRowValue == Row, Columns.TableColumnSortComparator == KeyPathComparator<Row> {
    // --- [CONFIGURATION]
    private let rows: OrderedDictionary<Row.ID, Row>
    private let include: ((Row) -> Bool)?
    private let customization: Binding<TableColumnCustomization<Row>>?
    private let activate: ((Row) -> Void)?
    private let columns: () -> Columns
    private let empty: () -> EmptyContent

    @Binding private var selection: Set<Row.ID>
    @Binding private var ordering: [KeyPathComparator<Row>]
    @State private var localCustomization = TableColumnCustomization<Row>()

    public init(
        _ rows: [Row],
        selection: Binding<Set<Row.ID>>,
        sortOrder: Binding<[KeyPathComparator<Row>]>,
        columnCustomization: Binding<TableColumnCustomization<Row>>? = nil,
        include: ((Row) -> Bool)? = nil,
        activate: ((Row) -> Void)? = nil,
        @ViewBuilder empty: @escaping () -> EmptyContent = { EmptyView() },
        @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns,
    ) {
        self.rows = OrderedDictionary(rows.lazy.map { row in (row.id, row) }, uniquingKeysWith: { first, _ in first })
        _selection = selection
        _ordering = sortOrder
        customization = columnCustomization
        self.include = include
        self.activate = activate
        self.columns = columns
        self.empty = empty
    }

    // --- [PRESENTATION]

    public var body: some View {
        let visible = include.map { include in rows.filter { entry in include(entry.value) } } ?? rows
        let displayed = ordering.isEmpty ? visible.values.elements : visible.values.sorted(using: ordering)
        let visibleIDs = visible.keys
        let selected = selection
        let unknown = selected.filter { rows[$0] == nil }
        let selectionCount = selected.count - unknown.count
        let visibleSelection = Binding<Set<Row.ID>>(
            get: { selection.filter(visibleIDs.contains) },
            set: { update, transaction in
                let current = selection
                let next = current.filter { !visibleIDs.contains($0) }.union(update.lazy.filter(visibleIDs.contains))
                if next != current { $selection.transaction(transaction).wrappedValue = next }
            },
        )
        let primaryAction = activate.map { activate -> (Set<Row.ID>) -> Void in
            { ids in
                guard ids.count == 1, let id = ids.first, let row = visible[id] else { return }
                activate(row)
            }
        }
        VStack(alignment: .leading, spacing: 0) {
            Table(
                displayed,
                selection: visibleSelection,
                sortOrder: $ordering,
                columnCustomization: customization ?? $localCustomization,
                columns: columns,
            )
            .overlay { if displayed.isEmpty { empty() } }
            .contextMenu(forSelectionType: Row.ID.self, menu: { _ in EmptyView() }, primaryAction: primaryAction)

            if !visibleIDs.isEmpty || selectionCount > 0 {
                HStack {
                    if !visibleIDs.isEmpty {
                        Button {
                            visibleSelection.wrappedValue = visibleIDs.isSubset(of: selection) ? [] : Set(visibleIDs)
                        } label: {
                            if visibleIDs.isSubset(of: selected) {
                                Text("Deselect Results", bundle: .module)
                            } else {
                                Text("Select Results", bundle: .module)
                            }
                        }
                    }
                    Spacer()
                    Text("\(selectionCount) selected", bundle: .module)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
            }
        }
        .onChange(of: unknown, initial: true) { _, unknown in
            if !unknown.isEmpty { selection.subtract(unknown) }
        }
    }
}

public struct ValidatedTableField<Value: Equatable, Failure: Error, Field: View>: View {
    // --- [DRAFT]

    private struct Cell: Equatable {
        let id: AnyHashable
        let value: Value
    }

    private struct Draft {
        let base: Cell
        let proposed: Value
        let transaction: Transaction
        var failure: Failure?
    }

    private let validate: (Value) throws(Failure) -> Void
    private let source: EditableField<Value>
    @State private var draft: Draft?

    private var cell: Cell? {
        source.value.map { Cell(id: source.id, value: $0) }
    }

    private func submit() {
        guard var draft, draft.base == cell else {
            self.draft = nil
            return
        }
        let result = Result { () throws(Failure) in try validate(draft.proposed) }
        guard draft.base == cell else {
            self.draft = nil
            return
        }
        switch result {
            case .success:
                let accepted = source.commit(draft.proposed, replacing: draft.base.value, transaction: draft.transaction)
                if accepted != nil || draft.base != cell {
                    self.draft = nil
                } else {
                    draft.failure = nil
                    self.draft = draft
                }
            case .failure(let failure):
                draft.failure = failure
                self.draft = draft
        }
    }

    // --- [PRESENTATION]

    private let message: (Failure) -> Text
    private let field: (Binding<Value>) -> Field
    @Environment(\.interfaceTheme) private var theme

    public init(
        value: EditableField<Value>,
        validate: @escaping (Value) throws(Failure) -> Void,
        message: @escaping (Failure) -> Text,
        @ViewBuilder field: @escaping (Binding<Value>) -> Field,
    ) {
        source = value
        self.validate = validate
        self.message = message
        self.field = field
    }

    public var body: some View {
        let base = cell
        VStack(alignment: .leading, spacing: 2) {
            if let base {
                field(
                    Binding(
                        get: {
                            guard let current = cell else { return base.value }
                            return draft?.base == current ? (draft?.proposed ?? current.value) : current.value
                        },
                        set: { update, transaction in
                            guard cell == base, draft?.base != base || draft?.proposed != update else { return }
                            $draft.transaction(transaction).wrappedValue =
                                update == base.value ? nil : Draft(base: base, proposed: update, transaction: transaction)
                        },
                    )
                )
                .onSubmit { submit() }
                .submitScope()
                .onExitCommand { draft = nil }
                .id(base.id)

                if let draft, draft.base == base, let failure = draft.failure {
                    message(failure)
                        .font(.caption)
                        .foregroundStyle(theme.colors[.destructive])
                }
            }
        }
        .onChange(of: base) { _, current in
            if let draft, draft.base != current { self.draft = nil }
        }
    }
}
