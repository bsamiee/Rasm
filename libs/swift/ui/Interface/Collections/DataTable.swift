internal import Algorithms
public import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DataTable<Row: Identifiable & Sendable, Columns: TableColumnContent<Row, KeyPathComparator<Row>>, Actions: View>: View where Row.ID: Sendable {
    // --- [CONFIGURATION]

    private let rows: [Row]
    private let include: ((Row) -> Bool)?
    private let isSelectable: (Row) -> Bool
    private let pagination: (page: Binding<Int>, pageSize: Binding<Int>, pageSizes: Set<Int>)?
    private let customization: Binding<TableColumnCustomization<Row>>?
    private let showsBulkSelection: Bool
    private let onActivate: (@MainActor (Row.ID) -> Void)?
    private let columns: () -> Columns
    private let actions: @MainActor (Set<Row.ID>) -> Actions

    @Binding private var selection: Set<Row.ID>
    @Binding private var sortOrder: [KeyPathComparator<Row>]
    @State private var localCustomization = TableColumnCustomization<Row>()
    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive

    public init(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, onActivate: (@MainActor (Row.ID) -> Void)? = nil, include: ((Row) -> Bool)? = nil,
        isSelectable: @escaping (Row) -> Bool = { _ in true }, pagination: (page: Binding<Int>, pageSize: Binding<Int>, pageSizes: Set<Int>)? = nil,
        columnCustomization: Binding<TableColumnCustomization<Row>>? = nil, showsBulkSelection: Bool = false, @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns,
        @ContentBuilder actions: @escaping @MainActor (Set<Row.ID>) -> Actions
    ) {
        self.rows = rows.uniqued(on: \.id)
        _selection = selection
        _sortOrder = sortOrder
        self.onActivate = onActivate
        self.include = include
        self.isSelectable = isSelectable
        self.pagination = pagination
        customization = columnCustomization
        self.showsBulkSelection = showsBulkSelection
        self.columns = columns
        self.actions = actions
    }

    public init(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, onActivate: (@MainActor (Row.ID) -> Void)? = nil, include: ((Row) -> Bool)? = nil,
        isSelectable: @escaping (Row) -> Bool = { _ in true }, pagination: (page: Binding<Int>, pageSize: Binding<Int>, pageSizes: Set<Int>)? = nil,
        columnCustomization: Binding<TableColumnCustomization<Row>>? = nil, showsBulkSelection: Bool = false, @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns
    ) where Actions == EmptyView {
        self.init(
            rows, selection: selection, sortOrder: sortOrder, onActivate: onActivate, include: include, isSelectable: isSelectable, pagination: pagination, columnCustomization: columnCustomization,
            showsBulkSelection: showsBulkSelection, columns: columns
        ) { _ in EmptyView() }
    }

    // --- [PRESENTATION]

    public var body: some View {
        let filtered = include.map { rows.filter($0) } ?? rows
        let matching = sortOrder.isEmpty ? filtered : filtered.sorted(using: sortOrder)
        let eligible = Set(rows.lazy.filter(isSelectable).map(\.id))
        let pager = pagination.map { Pagination(page: $0.page, itemCount: matching.count, pageSize: $0.pageSize, pageSizes: $0.pageSizes) }
        let displayed = matching[pager?.window.itemIndices ?? matching.indices]
        let pageIDs = eligible.intersection(displayed.lazy.map(\.id))
        let resultIDs = showsBulkSelection && displayed.count != matching.count ? eligible.intersection(matching.lazy.map(\.id)) : pageIDs
        let selected = selection.intersection(eligible)
        let bulk =
            showsBulkSelection && (!resultIDs.isEmpty || !selected.isEmpty)
            ? [
                (ids: pageIDs == resultIDs ? [] : pageIDs, select: LocalizedStringResource("Select Page", bundle: .module), deselect: LocalizedStringResource("Deselect Page", bundle: .module)),
                (ids: resultIDs, select: LocalizedStringResource("Select Results", bundle: .module), deselect: LocalizedStringResource("Deselect Results", bundle: .module))
            ].filter { !$0.ids.isEmpty } : nil
        let nativeSelection = Binding(
            get: { selection.intersection(pageIDs) },
            set: { ids, transaction in
                let retained = selection.intersection(eligible).subtracting(pageIDs)
                $selection.transaction(transaction).wrappedValue = retained.union(ids.intersection(pageIDs))
            })
        let primaryAction: ((Set<Row.ID>) -> Void)? = onActivate == nil ? nil : { ids in (appearsActive ? activation(in: displayed, for: ids.intersection(pageIDs)) : nil)?() }

        VStack(spacing: 0) {
            Table(of: Row.self, selection: nativeSelection, sortOrder: $sortOrder, columnCustomization: customization ?? $localCustomization, columns: columns) {
                ForEach(displayed) { row in TableRow(row).selectionDisabled(!pageIDs.contains(row.id)) }
            }.contextMenu(
                forSelectionType: Row.ID.self,
                menu: { ids in
                    let current = ids.intersection(pageIDs)
                    activation(in: displayed, for: current).map { open in Button(LocalizedStringResource("Open", bundle: .module), action: open) }
                    actions(current)
                }, primaryAction: primaryAction)
            bulk.map { scopes in
                HStack(spacing: theme.spacing.sm) {
                    ForEach(scopes, id: \.select.key) { scope in
                        Button(scope.ids.isSubset(of: selected) ? scope.deselect : scope.select) {
                            let current = selection.intersection(eligible)
                            selection = scope.ids.isSubset(of: current) ? current.subtracting(scope.ids) : current.union(scope.ids)
                        }
                    }
                    Spacer()
                    Text("\(selected.count) selected", bundle: .module).foregroundStyle(.secondary)
                }.padding(theme.spacing.sm)
            }
            pager?.padding(theme.spacing.sm)
        }.correcting($selection, to: selected).scrollContentBackground(.hidden).background(theme.colors.canvas)
    }

    private func activation(in displayed: ArraySlice<Row>, for ids: Set<Row.ID>) -> (@MainActor () -> Void)? {
        onActivate.flatMap { activate in displayed.first { row in ids.contains(row.id) }.map { row in { @MainActor in activate(row.id) } } }
    }
}

public struct ValidatedTableField<ID: Hashable, Value: Equatable>: View {
    // --- [DRAFT]

    private struct Cell: Equatable {
        let id: ID
        let value: Value
    }

    private struct Draft {
        let origin: Cell
        let text: String
        var change: (text: String, transaction: Transaction)?
        var validation: FieldValidation = .valid
    }

    @State private var draft: Draft?
    @FocusState private var focused: Bool

    private let field: EditableField<ID, Value>
    private let title: Text
    private let format: (Value) -> String
    private let parse: (String) -> Value?
    private let rule: FieldRule<Value>?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.fieldValidation) private var fieldValidation

    private var cell: Cell? { field.value.map { Cell(id: field.id, value: $0) } }

    public init(_ title: Text, field: EditableField<ID, Value>, format: @escaping (Value) -> String, parse: @escaping (String) -> Value?, rule: FieldRule<Value>? = nil) {
        self.title = title
        self.field = field
        self.format = format
        self.parse = parse
        self.rule = rule
    }

    // --- [PRESENTATION]

    public var body: some View {
        let live = cell
        let active = draft.flatMap { $0.origin == live ? $0 : nil }
        Group {
            switch (live, active) {
            case (_, let edit?):
                let text = Binding(
                    get: { draft?.change?.text ?? edit.text },
                    set: { proposed, transaction in
                        switch draft {
                        case var next? where next.origin == edit.origin && next.origin == cell:
                            next.change = proposed == next.text ? nil : (proposed, transaction)
                            next.validation = .valid
                            $draft.transaction(transaction).wrappedValue = next
                        default: break
                        }
                    })
                let feedback = fieldValidation.merging(with: edit.validation).traits
                HStack(spacing: theme.spacing.xxs) {
                    TextField(text: text) { title }.textFieldStyle(.plain).focused($focused).onSubmit(commit).submitScope().onKeyPress(.escape) {
                        let composing = fieldHasMarkedText
                        draft = composing ? draft : nil
                        return composing ? .ignored : .handled
                    }.accessibilityCustomContent(AccessibilityCustomContentKey("Validation"), feedback.caption, importance: .high)
                    feedback.caption.map { message in Image(systemName: "exclamationmark.circle").foregroundStyle(theme.colors[feedback.role ?? .destructive]).help(message).accessibilityHidden(true) }
                }.onAppear { focused = true }
            case let (live?, nil):
                let text = format(live.value)
                Button {
                    draft = Draft(origin: live, text: text)
                } label: {
                    Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).help(Text("Edit", bundle: .module)).accessibilityLabel(title).accessibilityValue(Text(verbatim: text))
            case (nil, nil): EmptyView()
            }
        }.onChange(of: live) { _, latest in draft = draft?.origin == latest ? draft : nil }.onChange(of: isEnabled) { _, enabled in draft = enabled ? draft : nil }.onChange(of: focused) {
            _, focused in draft = focused ? draft : nil
        }.onDisappear { draft = nil }
    }

    // --- [COMMIT]

    private func commit() {
        switch (draft, isEnabled, fieldHasMarkedText) {
        case (let edit?, true, false) where edit.origin == cell:
            switch edit.change {
            case nil: draft = nil
            case let change?:
                let proposed = parse(change.text)
                let validation = proposed.map { rule?.evaluate($0) ?? .valid } ?? .invalid(Text("Enter a valid value.", bundle: .module))
                switch validation.isInvalid ? nil : proposed {
                case nil: draft?.validation = validation
                case let value? where edit.origin == cell:
                    let refused = FieldValidation.invalid(Text("Could not save the value.", bundle: .module))
                    switch field.commit(value, replacing: edit.origin.value, transaction: change.transaction) {
                    case let accepted? where field.value == accepted: draft = nil
                    default: draft?.validation = refused
                    }
                case .some: draft = nil
                }
            }
        default: break
        }
    }
}
