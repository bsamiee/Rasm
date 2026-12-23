internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class DataTableProjectionCache<Row: Identifiable & Sendable> where Row.ID: Sendable {
    enum DataKey: Equatable {
        case explicit(AnyHashable)
        case instance(UUID)
    }

    private var source: (key: DataKey, rows: [Row])?
    private var arrangement: (included: [Bool]?, sortOrder: [KeyPathComparator<Row>], rows: [Row])?
    private var eligibility: (selectable: [Bool], ids: Set<Row.ID>)?

    func resolve(key: DataKey, rows: [Row], include: ((Row) -> Bool)?, isSelectable: (Row) -> Bool, sortOrder: [KeyPathComparator<Row>]) -> (matching: [Row], eligible: Set<Row.ID>) {
        let unique = uniqueRows(of: rows, for: key)
        let included = include.map { unique.map($0) }
        let selectable = unique.map(isSelectable)
        return (arranged(unique, included: included, sortOrder: sortOrder), eligible(unique, selectable: selectable))
    }

    private func uniqueRows(of rows: [Row], for key: DataKey) -> [Row] {
        switch source {
        case let hit? where hit.key == key: return hit.rows
        default:
            let unique = rows.uniqued(on: \.id)
            (source, arrangement, eligibility) = ((key, unique), nil, nil)
            return unique
        }
    }

    private func arranged(_ rows: [Row], included: [Bool]?, sortOrder: [KeyPathComparator<Row>]) -> [Row] {
        switch arrangement {
        case let hit? where hit.included == included && hit.sortOrder == sortOrder: return hit.rows
        default:
            let filtered = included.map { zip(rows, $0).compactMap { row, isIncluded in isIncluded ? row : nil } } ?? rows
            let arranged = sortOrder.isEmpty ? filtered : filtered.sorted(using: sortOrder)
            arrangement = (included, sortOrder, arranged)
            return arranged
        }
    }

    private func eligible(_ rows: [Row], selectable: [Bool]) -> Set<Row.ID> {
        switch eligibility {
        case let hit? where hit.selectable == selectable: return hit.ids
        default:
            let ids = Set(zip(rows, selectable).lazy.filter(\.1).map(\.0.id))
            eligibility = (selectable, ids)
            return ids
        }
    }
}

public struct DataTable<Row: Identifiable & Sendable, Columns: TableColumnContent<Row, KeyPathComparator<Row>>, Actions: View>: View where Row.ID: Sendable {
    private let rows: [Row]
    private let revision: AnyHashable?
    private let instanceToken = UUID()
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
    @State private var projectionCache = DataTableProjectionCache<Row>()
    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    public init(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, revision: AnyHashable? = nil, onActivate: (@MainActor (Row.ID) -> Void)? = nil,
        include: ((Row) -> Bool)? = nil, isSelectable: @escaping (Row) -> Bool = { _ in true }, pagination: (page: Binding<Int>, pageSize: Binding<Int>, pageSizes: Set<Int>)? = nil,
        columnCustomization: Binding<TableColumnCustomization<Row>>? = nil, showsBulkSelection: Bool = false, @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns,
        @ContentBuilder actions: @escaping @MainActor (Set<Row.ID>) -> Actions
    ) {
        self.rows = rows
        self.revision = revision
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
        _ rows: [Row], selection: Binding<Set<Row.ID>>, sortOrder: Binding<[KeyPathComparator<Row>]>, revision: AnyHashable? = nil, onActivate: (@MainActor (Row.ID) -> Void)? = nil,
        include: ((Row) -> Bool)? = nil, isSelectable: @escaping (Row) -> Bool = { _ in true }, pagination: (page: Binding<Int>, pageSize: Binding<Int>, pageSizes: Set<Int>)? = nil,
        columnCustomization: Binding<TableColumnCustomization<Row>>? = nil, showsBulkSelection: Bool = false, @TableColumnBuilder<Row, KeyPathComparator<Row>> columns: @escaping () -> Columns
    ) where Actions == EmptyView {
        self.init(
            rows, selection: selection, sortOrder: sortOrder, revision: revision, onActivate: onActivate, include: include, isSelectable: isSelectable, pagination: pagination,
            columnCustomization: columnCustomization, showsBulkSelection: showsBulkSelection, columns: columns
        ) { _ in EmptyView() }
    }

    public var body: some View {
        let dataKey: DataTableProjectionCache<Row>.DataKey = revision.map(DataTableProjectionCache<Row>.DataKey.explicit) ?? .instance(instanceToken)
        let projection = projectionCache.resolve(key: dataKey, rows: rows, include: include, isSelectable: isSelectable, sortOrder: sortOrder)
        let matching = projection.matching
        let eligible = projection.eligible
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
        let nativeSelection = $selection.visibleSelection(in: eligible, visible: pageIDs, permitsChanges: isEnabled)
        let primaryAction: ((Set<Row.ID>) -> Void)? = onActivate == nil ? nil : { ids in (appearsActive ? activation(for: ids.intersection(pageIDs)) : nil)?() }

        VStack(spacing: 0) {
            Table(of: Row.self, selection: nativeSelection, sortOrder: $sortOrder, columnCustomization: customization ?? $localCustomization, columns: columns) {
                ForEach(displayed) { row in TableRow(row).selectionDisabled(!pageIDs.contains(row.id)) }
            }.contextMenu(
                forSelectionType: Row.ID.self,
                menu: { ids in
                    let current = ids.intersection(pageIDs)
                    activation(for: current).map { open in Button(LocalizedStringResource("Open", bundle: .module), action: open) }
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
                    Text("\(selected.count) selected", bundle: .module).font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
                }.padding(theme.spacing.sm)
            }
            pager?.padding(theme.spacing.sm)
        }.correcting($selection, to: selected).scrollContentBackground(.hidden).background(theme.colors.canvas)
    }

    private func activation(for ids: Set<Row.ID>) -> (@MainActor () -> Void)? {
        switch (isEnabled && ids.count == 1, onActivate, ids.first) {
        case (true, let activate?, let id?): { @MainActor in activate(id) }
        default: nil
        }
    }
}

public struct ValidatedTableField<ID: Hashable, Value: Equatable>: View {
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
    @State private var isEditingFocused = false
    @State private var isComposing = false
    @FocusState private var isEditButtonFocused: Bool

    private let field: EditableField<ID, Value>
    private let title: Text
    private let format: (Value) -> String
    private let parse: (String) -> Value?
    private let rule: FieldRule<Value>?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.fieldValidation) private var fieldValidation
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast

    public init(_ title: Text, field: EditableField<ID, Value>, format: @escaping (Value) -> String, parse: @escaping (String) -> Value?, rule: FieldRule<Value>? = nil) {
        self.title = title
        self.field = field
        self.format = format
        self.parse = parse
        self.rule = rule
    }

    private var cell: Cell? { field.value.map { Cell(id: field.id, value: $0) } }

    public var body: some View {
        let live = cell
        let active = draft.flatMap { $0.origin == live ? $0 : nil }
        let bodyFont = theme.typography.body.resolve(in: fontContext).ctFont as NSFont
        let ink = NSColor(cgColor: theme.colors.resolved(for: colorScheme, contrast: contrast)[isEnabled ? .primary : .disabled].cgColor) ?? .labelColor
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
                    NativeSingleLineField(
                        text: text, accessibilityLabel: String(localized: "Edit", bundle: .module), font: bodyFont, textColor: ink, isEnabled: isEnabled, initiallyFocused: true,
                        isFocused: $isEditingFocused, isComposing: $isComposing,
                        commands: NativeFieldCommands(
                            onSubmit: { _ in
                                commit()
                                return true
                            },
                            onCancel: {
                                draft = nil
                                return true
                            })
                    ).accessibilityLabel(title).accessibilityCustomContent(AccessibilityCustomContentKey("Validation"), feedback.caption, importance: .high)
                    feedback.caption.map { message in Image(systemName: "exclamationmark.circle").foregroundStyle(theme.colors[feedback.role ?? .destructive]).help(message).accessibilityHidden(true) }
                }
            case (let live?, nil):
                let text = format(live.value)
                Button {
                    draft = Draft(origin: live, text: text)
                } label: {
                    Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).focused($isEditButtonFocused).focusEffectDisabled().focusVisibleRing(isFocused: isEditButtonFocused).help(Text("Edit", bundle: .module)).accessibilityLabel(title)
                    .accessibilityValue(Text(verbatim: text))
            case (nil, nil): EmptyView()
            }
        }.onChange(of: live) { _, latest in draft = draft?.origin == latest ? draft : nil }.onChange(of: isEnabled) { _, enabled in draft = enabled ? draft : nil }.onChange(of: isEditingFocused) {
            previous, current in
            switch (previous, current) {
            case (true, false): draft = nil
            default: break
            }
        }.onDisappear {
            draft = nil
            isComposing = false
        }
    }

    private func commit() {
        switch (draft, isEnabled, isComposing) {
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
