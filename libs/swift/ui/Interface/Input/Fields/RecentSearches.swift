internal import Algorithms
internal import Color
public import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecentSearches: RawRepresentable, Codable, Equatable, Sendable {
    public private(set) var searches: [String]

    public init() { searches = [] }

    public init(rawValue: String) { searches = rawValue.split(whereSeparator: \.isNewline).map(String.init) }

    public var rawValue: String { searches.joined(separator: "\n") }

    public mutating func record(_ text: String, limit: Int, locale: Locale = .current) {
        let search = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        searches = search.isEmpty ? searches : Self.distinct([search] + searches, limit: limit, locale: locale)
    }

    public mutating func clear() { searches = [] }

    static func distinct(_ searches: [String], limit: Int, locale: Locale) -> [String] {
        Array(
            searches.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.uniqued { search in search.folding(options: .caseInsensitive, locale: locale) }.prefix(
                max(0, limit)))
    }
}

struct RecentSearchMenu: View {
    @Environment(\.theme.symbols) private var symbols
    let searches: [String]
    let clear: () -> Void
    let choose: (String) -> Void

    var body: some View {
        let icon = Image(systemName: symbols.search.name).imageScale(.small).accessibilityHidden(true)
        if searches.isEmpty {
            icon.foregroundStyle(.theme(.secondary))
        } else {
            Menu {
                Section {
                    ForEach(searches, id: \.self) { search in Button(search) { choose(search) } }
                } header: {
                    Text(.recentSearches)
                }
                Button(LocalizedStringResource.clearRecentSearches, action: clear)
            } label: {
                icon
            }.menuStyle(.button).buttonStyle(.borderless).fixedSize().accessibilityLabel(Text(.recentSearches))
        }
    }
}
