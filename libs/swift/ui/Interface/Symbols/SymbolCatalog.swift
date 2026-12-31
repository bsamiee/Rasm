internal import Algorithms
internal import Encoding
public import Foundation
public import IdentifiedCollections
public import Search

// --- [TYPES] ---------------------------------------------------------------------------

public struct SymbolCatalog: Sendable {
    public struct Symbol: Identifiable, Hashable, Sendable {
        public let id: String
        public let keywords: [String]
        public let categories: [Category.ID]
        public let release: Release.ID?
        public let filled: String?
        public let formerNames: [String]
        public let scripts: [String]
        public let takesVariableValue: Bool
        public let isMulticolor: Bool
        fileprivate let ownUse: String?

        public var restriction: LocalizedStringResource? { ownUse.map(SymbolCatalog.translated) }
    }

    public struct Category: Identifiable, Equatable, Sendable {
        public let id: String
        public let icon: SystemSymbol
        public let symbols: [Symbol.ID]

        public var title: LocalizedStringResource { SymbolCatalog.translated("sfsymbols-category-" + id) }
    }

    public struct Release: Identifiable, Hashable, Sendable {
        public let id: String
        public let platforms: [String: String]
    }

    struct Lists: Sendable {
        struct Subject: Decodable, Sendable {
            let key: String
            let icon: String
        }

        struct Availability: Decodable, Sendable {
            private enum CodingKeys: String, CodingKey {
                case symbols
                case releases = "year_to_release"
            }

            var symbols: [String: String] = [:]
            var releases: [String: [String: String]] = [:]
        }

        var order: [String] = []
        var subjects: [Subject] = []
        var categories: [String: [String]] = [:]
        var words: [String: [String]] = [:]
        var availability = Availability()
        var aliases: [String: String] = [:]
        var filled: [String: String] = [:]
        var restrictions: [String: String] = [:]
    }

    public static let system = Task { Result { () throws(InterfaceError) in try SymbolCatalog() } }

    private static let translations = LocalizedStringResource.BundleDescription.atURL(URL(filePath: "/System/Library/PrivateFrameworks/SFSymbols.framework"))

    public let symbols: IdentifiedArrayOf<Symbol>
    public let categories: IdentifiedArrayOf<Category>
    public let releases: IdentifiedArrayOf<Release>
    private let current: [String: Symbol.ID]

    public init(at folder: URL = URL(filePath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources")) throws(InterfaceError) {
        self.init(
            Lists(
                order: try Self.list("symbol_order.plist", in: folder), subjects: try Self.list("categories.plist", in: folder), categories: try Self.list("symbol_categories.plist", in: folder),
                words: try Self.list("symbol_search.plist", in: folder), availability: try Self.list("name_availability.plist", in: folder), aliases: try Self.list("name_aliases.strings", in: folder),
                filled: try Self.list("nofill_to_fill.strings", in: folder), restrictions: try Self.list("symbol_restrictions.strings", in: folder)))
    }

    init(_ lists: Lists) {
        let order = Array(lists.order.uniqued())
        let names = Set(order)
        let scripts = Set(Locale.availableIdentifiers.compactMap { identifier in Locale(identifier: identifier).language.languageCode?.identifier }).union(["rtl"])
        let variants: [(name: String, base: String)] = order.compactMap { name in
            name.lastIndex(of: ".").flatMap { dot in
                let base = String(name[..<dot])
                return scripts.contains(String(name[name.index(after: dot)...])) && names.contains(base) ? (name, base) : nil
            }
        }
        let bases = Dictionary(variants.map { variant in (variant.name, variant.base) }, uniquingKeysWith: { first, _ in first })
        let drawn = Dictionary(grouping: variants, by: \.base).mapValues { group in group.map(\.name) }
        let former = Dictionary(grouping: lists.aliases) { alias in bases[alias.value] ?? alias.value }.mapValues { group in group.map(\.key).sorted() }
        let symbols: [Symbol] = order.lazy.filter { name in bases[name] == nil }.map { (name: String) -> Symbol in
            let categories: [String] = lists.categories[name] ?? []
            let shapes: [String] = drawn[name] ?? []
            let restriction = lists.restrictions[name] ?? shapes.lazy.compactMap { shape in lists.restrictions[shape] }.first
            return Symbol(
                id: name, keywords: lists.words[name] ?? [], categories: categories.filter { category in !["variable", "multicolor"].contains(category) }, release: lists.availability.symbols[name],
                filled: lists.filled[name], formerNames: former[name] ?? [], scripts: shapes, takesVariableValue: categories.contains("variable"), isMulticolor: categories.contains("multicolor"),
                ownUse: restriction)
        }
        let memberships: [(category: String, symbol: String)] = symbols.flatMap { symbol in symbol.categories.map { category in (category, symbol.id) } }
        let members = Dictionary(grouping: memberships, by: \.category)
        self.symbols = IdentifiedArray(symbols, uniquingIDsWith: { first, _ in first })
        categories = IdentifiedArray(
            lists.subjects.compactMap { (subject: Lists.Subject) -> Category? in
                members[subject.key].map { group in Category(id: subject.key, icon: SystemSymbol(subject.icon), symbols: group.map(\.symbol)) }
            }, uniquingIDsWith: { first, _ in first })
        let released: [Release] = lists.availability.releases.map { release in Release(id: release.key, platforms: release.value) }
        let ordered = released.sorted { (first: Release, second: Release) -> Bool in first.id.compare(second.id, options: .numeric) == .orderedAscending }
        releases = IdentifiedArray(ordered, uniquingIDsWith: { first, _ in first })
        current = lists.aliases.mapValues { name in bases[name] ?? name }.merging(bases) { alias, _ in alias }
    }

    private static func list<Value: Decodable>(_ name: String, in folder: URL) throws(InterfaceError) -> Value {
        let file = folder.appending(path: name)
        let data = try InterfaceError.filing(file) { try Data(contentsOf: file) }
        return try InterfaceError.catching(PropertyListDecoder().decode(Value.self, from: data)) { failure in .decoding(file, failure) }
    }

    private static func translated(_ key: String) -> LocalizedStringResource { LocalizedStringResource(String.LocalizationValue(key), bundle: translations) }

    public subscript(name: String) -> Symbol? { symbols[id: current[name] ?? name] }

    public func index(in locale: Locale = .current, readsSpokenNames: Bool = true) -> SearchIndex<Symbol> {
        index(over: symbols, in: locale, labels: readsSpokenNames ? spokenNames(of: symbols) : [:])
    }

    func spokenNames(of symbols: some Sequence<Symbol>) -> [Symbol.ID: String] {
        Dictionary(uniqueKeysWithValues: symbols.compactMap { symbol in SystemSymbol(symbol.id).spokenName.map { (symbol.id, $0) } })
    }

    func index(over symbols: some Sequence<Symbol>, in locale: Locale, labels: [Symbol.ID: String]) -> SearchIndex<Symbol> {
        let titles = Dictionary(uniqueKeysWithValues: categories.map { category in (category.id, category.title.resolved(in: locale)) })
        return SearchIndex(symbols, locale: locale) { symbol in
            let names = chain(chain([symbol.id], symbol.scripts), symbol.formerNames)
            let subjects = chain(symbol.keywords, symbol.categories.lazy.compactMap { category in titles[category] })
            return SearchableCandidate(title: labels[symbol.id] ?? symbol.id, keywords: Array(chain(names, subjects).uniqued()))
        }
    }
}
