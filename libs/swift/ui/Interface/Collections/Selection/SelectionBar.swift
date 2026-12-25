internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SelectionBar<ID: Hashable & Sendable>: View {
    @Binding private var selection: Set<ID>
    private let page: Set<ID>
    private let results: Set<ID>

    @Environment(\.theme) private var theme

    public init(_ selection: Binding<Set<ID>>, page: Set<ID>, results: Set<ID>) {
        _selection = selection
        self.page = page
        self.results = results
    }

    public var body: some View {
        HStack(spacing: theme.spacing.sm) {
            page.count < results.count ? toggle(page, select: .selectPage, deselect: .deselectPage) : nil
            toggle(results, select: LocalizedStringResource("Select Results", bundle: .module), deselect: LocalizedStringResource("Deselect Results", bundle: .module))
            Spacer()
            Text("\(selection.count) selected", bundle: .module).font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
        }
    }

    private func toggle(_ ids: Set<ID>, select: LocalizedStringResource, deselect: LocalizedStringResource) -> some View {
        let (title, toggled) = !ids.isEmpty && ids.isSubset(of: selection) ? (deselect, selection.subtracting(ids)) : (select, selection.union(ids))
        return Button(title) { selection = toggled }.disabled(ids.isEmpty)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func prunesSelection<ID: Hashable & Sendable>(_ selection: Binding<Set<ID>>, to rows: Set<ID>) -> some View {
        onChange(of: rows, initial: true) { _, rows in
            switch selection.wrappedValue.isSubset(of: rows) {
            case true: ()
            case false: selection.wrappedValue.formIntersection(rows)
            }
        }
    }
}

extension Binding {
    public func within<ID: Hashable & Sendable>(_ visible: Set<ID>) -> Self where Value == Set<ID> {
        Self(get: { wrappedValue.intersection(visible) }, set: { ids, transaction in self.transaction(transaction).wrappedValue = wrappedValue.subtracting(visible).union(ids.intersection(visible)) })
    }
}
