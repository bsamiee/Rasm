internal import Appearance
internal import CasePathsCore
public import Foundation
public import Interaction
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ValidatedTableField<ID: Hashable & Sendable, Value: Equatable & Sendable>: View {
    private let field: EditableField<ID, Value>
    private let title: LocalizedStringResource
    private let format: (Value) -> String
    private let parse: (String) -> Value?
    private let validate: (Value) -> ValidationStatus
    private let fallback: () -> Value

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    @State private var draft = ""
    @State private var status: ValidationStatus = .valid
    @FocusState private var isFocused: Bool

    public init(
        field: EditableField<ID, Value>,
        title: LocalizedStringResource,
        fallback: @autoclosure @escaping () -> Value,
        format: @escaping (Value) -> String,
        parse: @escaping (String) -> Value?,
        validate: @escaping (Value) -> ValidationStatus = { _ in .valid },
    ) {
        self.field = field
        self.title = title
        self.fallback = fallback
        self.format = format
        self.parse = parse
        self.validate = validate
    }

    public var body: some View {
        let outline = theme.radii.concentricShape(tier: .control)
        let borderRole: Palette.Role =
            switch status {
                case .valid: isFocused ? .accent : .borderSubtle
                case .warning: .warning
                case .invalid: .destructive
            }

        let statusNote: (text: String, role: Palette.Role)? =
            switch status {
                case .warning(let note?): (note, .warning)
                case .invalid(let note?): (note, .destructive)
                case .valid, .warning(nil), .invalid(nil): nil
            }

        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            TextField(String(localized: title), text: $draft)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .padding(.horizontal, theme.spacing.xs)
                .padding(.vertical, theme.spacing.xxs)
                .hairlineBorder(theme.colors[borderRole], in: outline, widthMultiplier: isFocused || status != .valid ? 1.5 : 1.0)
                .interactiveControl(validation: status, in: outline)
                .disabled(!isEnabled)
                .onAppear { syncFromField() }
                .onChange(of: field.value) { _, _ in
                    if !isFocused { syncFromField() }
                }
                .onSubmit { commitDraft() }
                .onChange(of: isFocused) { _, focused in
                    if !focused { commitDraft() }
                }
                .onKeyPress(.escape) {
                    syncFromField()
                    isFocused = false
                    return .handled
                }

            if let statusNote {
                Text(statusNote.text)
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors[statusNote.role])
            }
        }
    }

    private func syncFromField() {
        let current = field.value ?? fallback()
        draft = format(current)
        status = validate(current)
    }

    private func commitDraft() {
        guard let parsed = parse(draft) else {
            status = .invalid(nil)
            return
        }
        let nextStatus = validate(parsed)
        status = nextStatus
        guard !nextStatus.is(\.invalid) else { return }
        let expected = field.value ?? fallback()
        _ = field.commit(parsed, replacing: expected)
    }
}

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
        self.rows = rows
        self.selection = selection
        self.sortOrder = sortOrder
        self.onActivate = onActivate
        self.columns = columns
    }

    public var body: some View {
        let sortedRows = rows.sorted(using: sortOrder.wrappedValue)

        Table(sortedRows, selection: selection, sortOrder: sortOrder, columns: columns)
            .contextMenu(forSelectionType: Row.ID.self) { _ in
                EmptyView()
            } primaryAction: { selected in
                guard SelectionModel<Row.ID>.clickDisposition(isWindowActive: appearsActive, clickCount: 2) == .activate,
                    let target = selected.first
                else { return }
                onActivate?(target)
            }
            .onChange(of: rows.map(\.id)) { _, validIDs in
                let valid = Set(validIDs)
                let pruned = selection.wrappedValue.intersection(valid)
                if pruned != selection.wrappedValue {
                    selection.wrappedValue = pruned
                }
            }
            .background(theme.colors.canvas)
    }
}
