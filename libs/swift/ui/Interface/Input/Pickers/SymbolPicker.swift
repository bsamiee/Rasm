public import CoreFoundation
public import Foundation
internal import MemberwiseInit
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SymbolPickerMetrics: Hashable, Sendable {
    public var cellWidth: CGFloat = 40
    public var spacing: CGFloat? = nil
}

public struct SymbolPicker<Cell: View>: View {
    private struct Request: Equatable {
        var query = ""
        var category: SymbolCatalog.Category.ID?
        var indexes = 0
    }

    private let title: LocalizedStringResource
    @Binding private var selection: String?
    private let offers: @Sendable (SymbolCatalog.Symbol) -> Bool
    private let cell: (SymbolCatalog.Symbol) -> Cell

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var catalog: Result<SymbolCatalog, InterfaceError>?
    @State private var index: SearchIndex<SymbolCatalog.Symbol>?
    @State private var request = Request()
    @State private var shown: [SymbolCatalog.Symbol] = []

    public init(
        _ title: LocalizedStringResource, selection: Binding<String?>, offers: @escaping @Sendable (SymbolCatalog.Symbol) -> Bool = { symbol in symbol.restriction == nil },
        @ContentBuilder cell: @escaping (SymbolCatalog.Symbol) -> Cell
    ) { (self.title, _selection, self.offers, self.cell) = (title, selection, offers, cell) }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            switch catalog {
            case .success(let catalog)?:
                HStack(spacing: theme.spacing.sm) {
                    SearchField(text: $request.query)
                    Picker(LocalizedStringResource("Category", bundle: .module), selection: $request.category) {
                        Text("All", bundle: .module).tag(String?.none)
                        ForEach(catalog.categories) { category in Label(category.title, systemImage: category.icon.name).tag(Optional(category.id)) }
                    }.labelsHidden().fixedSize()
                }
                SelectableGrid(shown, selection: Binding(get: { selection }, set: { chosen in selection = chosen ?? selection })) { symbol, _ in
                    cell(symbol).help(symbol.id).accessibilityLabel(Text(verbatim: SystemSymbol(symbol.id).spokenName ?? symbol.id))
                }.theme { theme in (theme.grid.minimumCellWidth, theme.grid.spacing) = (theme.symbolPicker.cellWidth, theme.symbolPicker.spacing ?? theme.spacing.xs) }.overlay {
                    shown.isEmpty && !request.query.isEmpty ? ContentUnavailableView.search(text: request.query) : nil
                }
            case .failure(let error)?:
                TextField(text: Binding(get: { selection ?? "" }, set: { typed in selection = typed.isEmpty ? nil : typed }), prompt: Text(title)) { Text(title) }.textFieldStyle(.framed)
                    .fieldValidation(.warning(Text(verbatim: error.localizedDescription)))
            case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task(id: locale) { await load() }.task(id: request) {
            let found = await search(request, in: try? catalog?.get(), with: index)
            shown = Task.isCancelled ? shown : found
        }
    }

    private func load() async {
        catalog = await SymbolCatalog.system.value
        switch catalog {
        case .success(let catalog)?:
            await read(catalog, spokenNames: false)
            await read(catalog, spokenNames: true)
        case .failure?, nil: ()
        }
    }

    private func read(_ catalog: SymbolCatalog, spokenNames: Bool) async {
        let next = await names(of: catalog, spoken: spokenNames, in: locale)
        (index, request.indexes) = Task.isCancelled ? (index, request.indexes) : (next, request.indexes + 1)
    }

    @concurrent private nonisolated func names(of catalog: SymbolCatalog, spoken: Bool, in locale: Locale) async -> SearchIndex<SymbolCatalog.Symbol> {
        catalog.index(in: locale, readsSpokenNames: spoken)
    }

    @concurrent private nonisolated func search(_ request: Request, in catalog: SymbolCatalog?, with index: SearchIndex<SymbolCatalog.Symbol>?) async -> [SymbolCatalog.Symbol] {
        let isIncluded = { (symbol: SymbolCatalog.Symbol) in offers(symbol) && (request.category.map(symbol.categories.contains) ?? true) }
        return request.query.trimmingCharacters(in: .whitespaces).isEmpty ? catalog?.symbols.filter(isIncluded) ?? [] : index?.ranked(request.query, where: isIncluded) ?? []
    }
}

extension SymbolPicker where Cell == Artwork {
    public init(_ title: LocalizedStringResource, selection: Binding<String?>, offers: @escaping @Sendable (SymbolCatalog.Symbol) -> Bool = { symbol in symbol.restriction == nil }) {
        self.init(title, selection: selection, offers: offers) { symbol in Artwork.symbol(SystemSymbol(symbol.id)) }
    }
}
