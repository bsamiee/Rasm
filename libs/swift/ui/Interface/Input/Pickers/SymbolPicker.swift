public import CoreFoundation
internal import Encoding
public import Foundation
internal import IdentifiedCollections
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
        let query: UTF8Key
        let locale: Locale
        let isSpoken: Bool?
    }

    private let title: LocalizedStringResource

    @Binding private var selection: String?

    private let offers: (SymbolCatalog.Symbol) -> Bool
    private let cell: (SymbolCatalog.Symbol) -> Cell

    @Environment(\.theme) private var theme

    @State private var catalog: Result<SymbolCatalog, InterfaceError>?
    @State private var names: (index: SearchIndex<SymbolCatalog.Symbol>, labels: [SymbolCatalog.Symbol.ID: String], isSpoken: Bool)?
    @State private var query = ""
    @State private var category: SymbolCatalog.Category.ID?
    @State private var found: (request: Request, symbols: [SymbolCatalog.Symbol])?

    public init(
        _ title: LocalizedStringResource, selection: Binding<String?>, offers: @escaping (SymbolCatalog.Symbol) -> Bool = { symbol in symbol.restriction == nil },
        @ContentBuilder cell: @escaping (SymbolCatalog.Symbol) -> Cell
    ) { (self.title, _selection, self.offers, self.cell) = (title, selection, offers, cell) }

    public var body: some View {
        SearchLocaleReader { locale in
            VStack(alignment: .leading, spacing: theme.spacing.sm) {
                switch catalog {
                case .success(let catalog)?: symbols(of: catalog, in: locale)
                case .failure(let error)?:
                    TextField(text: $selection[omitting: ""], prompt: Text(title)) { Text(title) }.textFieldStyle(.framed).fieldValidation(.warning(Text(verbatim: error.localizedDescription)))
                case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task(id: locale) { await load(in: locale) }
        }
    }

    @ContentBuilder private func symbols(of catalog: SymbolCatalog, in locale: Locale) -> some View {
        let matcher = SearchMatcher(query, locale: locale)
        let request = Request(query: UTF8Key(query), locale: locale, isSpoken: names?.isSpoken)
        let results = found.flatMap { $0.request == request ? $0.symbols : nil }
        let shown = (matcher.isEmpty ? catalog.symbols.elements : results)?.filter { symbol in category.map(symbol.categories.contains) != false && offers(symbol) }
        HStack(spacing: theme.spacing.sm) {
            SearchField(text: $query)
            Picker(LocalizedStringResource.category, selection: $category) {
                Text(.all).tag(String?.none)
                ForEach(catalog.categories) { category in Label(category.title, systemImage: category.icon.name) }
            }.labelsHidden().fixedSize()
        }
        SelectableGrid(shown ?? [], selection: Binding(get: { selection }, set: { chosen in selection = chosen ?? selection })) { symbol, _ in
            cell(symbol).help(symbol.id).accessibilityLabel(Text(verbatim: names?.labels[symbol.id] ?? symbol.id))
        }.theme { theme in (theme.grid.minimumCellWidth, theme.grid.spacing) = (theme.symbolPicker.cellWidth, theme.symbolPicker.spacing ?? theme.spacing.xs) }.overlay {
            shown == nil ? ProgressView() : nil
            shown?.isEmpty == true && !matcher.isEmpty ? ContentUnavailableView.search(text: query) : nil
        }.task(id: request) {
            let hits = matcher.isEmpty ? nil : await names?.index.found(by: query)
            found = Task.isCancelled ? found : hits.map { (request, $0) }
        }
    }

    private func load(in locale: Locale) async {
        (names, found) = (nil, nil)
        let loaded = await SymbolCatalog.system.value
        catalog = Task.isCancelled ? catalog : loaded
        let listed = loaded.success
        await read(listed, in: locale, isSpoken: false)
        await read(listed, in: locale, isSpoken: true)
    }

    private func read(_ catalog: SymbolCatalog?, in locale: Locale, isSpoken: Bool) async {
        let read = Task.isCancelled ? nil : await catalog?.names(in: locale, isSpoken: isSpoken)
        names = Task.isCancelled ? names : read.map { (index: $0.index, labels: $0.labels, isSpoken: isSpoken) } ?? names
    }
}

extension SymbolPicker where Cell == Artwork {
    public init(_ title: LocalizedStringResource, selection: Binding<String?>, offers: @escaping (SymbolCatalog.Symbol) -> Bool = { symbol in symbol.restriction == nil }) {
        self.init(title, selection: selection, offers: offers) { symbol in Artwork.symbol(SystemSymbol(symbol.id)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SymbolCatalog {
    @concurrent fileprivate func names(in locale: Locale, isSpoken: Bool) async -> (index: SearchIndex<Symbol>, labels: [Symbol.ID: String]) {
        let listed = symbols.elements.lazy.prefix { _ in !Task.isCancelled }
        let labels = isSpoken ? spokenNames(of: listed) : [:]
        return (index(over: listed, in: locale, labels: labels), labels)
    }
}

extension SearchIndex<SymbolCatalog.Symbol> { @concurrent fileprivate func found(by query: String) async -> [Entry] { ranked(query) } }
