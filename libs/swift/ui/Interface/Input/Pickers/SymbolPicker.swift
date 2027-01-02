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
        let matching: SearchMatcher.Matching
        let isSpoken: Bool
    }

    private let title: LocalizedStringResource

    @Binding private var selection: String?

    private let offers: (SymbolCatalog.Symbol) -> Bool
    private let cell: (SymbolCatalog.Symbol) -> Cell

    @Environment(\.theme) private var theme
    @Environment(\.searchMatching) private var matching

    @State private var catalog: Result<SymbolCatalog, InterfaceError>?
    @State private var names: (locale: Locale, index: SearchIndex<SymbolCatalog.Symbol>, labels: [SymbolCatalog.Symbol.ID: String])?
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
            }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task { catalog = await SymbolCatalog.system.value }
        }
    }

    @ContentBuilder private func symbols(of catalog: SymbolCatalog, in locale: Locale) -> some View {
        let matcher = SearchMatcher(query, locale: locale, matching: matching)
        let active = names.flatMap { $0.locale == locale ? $0 : nil }
        let request = matcher.isEmpty ? nil : active.map { Request(query: UTF8Key(query), locale: locale, matching: matching, isSpoken: !$0.labels.isEmpty) }
        let results = found.flatMap { $0.request == request ? $0.symbols : nil }
        let shown = (matcher.isEmpty ? catalog.symbols.elements : results)?.filter { symbol in category.map(symbol.categories.contains) != false && offers(symbol) }
        HStack(spacing: theme.spacing.sm) {
            SearchField(text: $query)
            Picker(LocalizedStringResource.category, selection: $category) {
                Text(.all).tag(String?.none)
                ForEach(catalog.categories) { category in Label(category.title, systemImage: category.icon.name) }
            }.labelsHidden().fixedSize()
        }
        let (items, spokenQuery) = shown.map { ($0, query) } ?? ([], "")
        SelectableGrid(items, selection: $selection, allowsEmptySelection: false) { symbol, _ in cell(symbol).help(symbol.id).accessibilityLabel(Text(verbatim: active?.labels[symbol.id] ?? symbol.id))
        }.theme { theme in (theme.grid.minimumCellWidth, theme.grid.spacing) = (theme.symbolPicker.cellWidth, theme.symbolPicker.spacing ?? theme.spacing.xs) }.overlay {
            switch shown {
            case nil: ProgressView()
            case let list? where list.isEmpty && !matcher.isEmpty: ContentUnavailableView.search(text: query)
            case .some: EmptyView()
            }
        }.speaksMatches(items.count, of: spokenQuery).task(id: locale) {
            await read(catalog, in: locale, isSpoken: false)
            await read(catalog, in: locale, isSpoken: true)
        }.task(id: request) {
            let hits = request == nil ? nil : await active?.index.found(by: matcher)
            found = Task.isCancelled ? found : request.flatMap { request in hits.map { (request, $0) } }
        }
    }

    private func read(_ catalog: SymbolCatalog, in locale: Locale, isSpoken: Bool) async {
        let read = Task.isCancelled ? nil : await catalog.names(in: locale, isSpoken: isSpoken)
        names = Task.isCancelled ? names : read.map { (locale, $0.index, $0.labels) } ?? names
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

extension SearchIndex<SymbolCatalog.Symbol> { @concurrent fileprivate func found(by matcher: SearchMatcher) async -> [Entry]? { ranked(matcher) { _ in !Task.isCancelled } } }
