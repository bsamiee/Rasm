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
        public let filled: SystemSymbol?
        public let formerNames: [SystemSymbol]
        public let scripts: [SystemSymbol]
        public let takesVariableValue: Bool
        public let isMulticolor: Bool
        fileprivate let usage: String?
        fileprivate let translations: URL

        public var restriction: LocalizedStringResource? { usage.map { LocalizedStringResource(String.LocalizationValue($0), bundle: .atURL(translations)) } }
    }

    public struct Category: Identifiable, Equatable, Sendable {
        public let id: String
        public let icon: SystemSymbol
        public let symbols: [Symbol.ID]

        public let title: LocalizedStringResource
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

    public enum Resource: String, CaseIterable, Sendable {
        case order = "symbol_order.plist"
        case subjects = "categories.plist"
        case categories = "symbol_categories.plist"
        case words = "symbol_search.plist"
        case availability = "name_availability.plist"
        case aliases = "name_aliases.strings"
        case filled = "nofill_to_fill.strings"
        case restrictions = "symbol_restrictions.strings"
    }

    public static let translations = URL(filePath: "/System/Library/PrivateFrameworks/SFSymbols.framework")

    private enum Capability: String { case variable, multicolor }
    private enum Direction: String { case rtl }

    public let symbols: IdentifiedArrayOf<Symbol>
    public let categories: IdentifiedArrayOf<Category>
    public let releases: IdentifiedArrayOf<Release>
    private let current: [String: Symbol.ID]

    public init(
        folder: URL = URL(filePath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources"), translations: URL = Self.translations, categoryPrefix: String = "sfsymbols-category-",
        decoder: PropertyListDecoder = PropertyListDecoder(), filename: (Resource) -> String = \.rawValue
    ) throws(InterfaceError) {
        func list<Value: Decodable>(_ resource: Resource) throws(InterfaceError) -> Value {
            let file = folder.appending(path: filename(resource))
            let data = try InterfaceError.filing(file) { try Data(contentsOf: file) }
            return try InterfaceError.catching(decoder.decode(Value.self, from: data)) { failure in .decoding(file, failure) }
        }
        try self.init(
            Lists(
                order: list(.order), subjects: list(.subjects), categories: list(.categories), words: list(.words), availability: list(.availability), aliases: list(.aliases), filled: list(.filled),
                restrictions: list(.restrictions)), translations: translations, categoryPrefix: categoryPrefix)
    }

    init(_ lists: Lists, translations: URL = Self.translations, categoryPrefix: String = "sfsymbols-category-") {
        let order = Array(lists.order.uniqued())
        let names = Set(order)
        let scripts = Set(Locale.availableIdentifiers.compactMap { identifier in Locale(identifier: identifier).language.languageCode?.identifier })
        let variants: [(name: String, base: String)] = order.compactMap { name in
            name.lastIndex(of: ".").flatMap { dot in
                let base = String(name[..<dot])
                let suffix = String(name[name.index(after: dot)...])
                return names.contains(base) && (scripts.contains(suffix) || Direction(rawValue: suffix) != nil) ? (name, base) : nil
            }
        }
        let bases = Dictionary(uniqueKeysWithValues: variants.map { variant in (variant.name, variant.base) })
        let drawn = Dictionary(grouping: variants, by: \.base).mapValues { group in group.map(\.name) }
        let former = Dictionary(grouping: lists.aliases) { alias in bases[alias.value] ?? alias.value }.mapValues { group in group.map(\.key).sorted() }
        let symbols: [Symbol] = order.lazy.filter { name in bases[name] == nil }.map { (name: String) -> Symbol in
            let categories: [String] = lists.categories[name] ?? []
            let modes = Set(categories.compactMap(Capability.init(rawValue:)))
            let shapes: [String] = drawn[name] ?? []
            let restriction = lists.restrictions[name] ?? shapes.lazy.compactMap { shape in lists.restrictions[shape] }.first
            return Symbol(
                id: name, keywords: lists.words[name] ?? [], categories: categories.filter { Capability(rawValue: $0) == nil }, release: lists.availability.symbols[name],
                filled: lists.filled[name].map { SystemSymbol($0) }, formerNames: (former[name] ?? []).map { SystemSymbol($0) }, scripts: shapes.map { SystemSymbol($0) },
                takesVariableValue: modes.contains(.variable), isMulticolor: modes.contains(.multicolor), usage: restriction, translations: translations)
        }
        let members = Dictionary(grouping: symbols.lazy.flatMap { symbol in symbol.categories.lazy.map { (category: $0, symbol: symbol.id) } }, by: \.category)
        self.symbols = IdentifiedArray(uniqueElements: symbols)
        categories = IdentifiedArray(
            lists.subjects.compactMap { (subject: Lists.Subject) -> Category? in
                members[subject.key].map { group in
                    Category(
                        id: subject.key, icon: SystemSymbol(subject.icon), symbols: group.map(\.symbol),
                        title: LocalizedStringResource(String.LocalizationValue(categoryPrefix + subject.key), bundle: .atURL(translations)))
                }
            }, uniquingIDsWith: { first, _ in first })
        let released: [Release] = lists.availability.releases.map { release in Release(id: release.key, platforms: release.value) }
        releases = IdentifiedArray(uniqueElements: released.sorted(using: KeyPathComparator(\.id, comparator: String.Comparator(options: .numeric))))
        current = lists.aliases.mapValues { name in bases[name] ?? name }.merging(bases) { alias, _ in alias }
    }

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
            let names = chain([symbol.id], chain(symbol.scripts, symbol.formerNames).lazy.map(\.name))
            let subjects = chain(symbol.keywords, symbol.categories.lazy.compactMap { category in titles[category] })
            return SearchableCandidate(title: labels[symbol.id] ?? symbol.id, keywords: Array(chain(names, subjects).uniqued()))
        }
    }
}
