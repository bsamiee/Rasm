internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecentSearches: RawRepresentable, Codable, Equatable, Sendable {
    public private(set) var searches: [String]

    public init() { searches = [] }

    public init(rawValue: String) { searches = rawValue.split(whereSeparator: \.isNewline).map(String.init) }

    public var rawValue: String { searches.joined(separator: "\n") }

    public mutating func record(_ text: String, limit: Int) {
        let search = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        searches = search.isEmpty ? searches : Array(([search] + searches.filter { held in held.localizedCaseInsensitiveCompare(search) != .orderedSame }).prefix(max(0, limit)))
    }

    public mutating func clear() { searches = [] }
}

struct RecentSearchMenu: View {
    @Binding var recents: RecentSearches
    let choose: (String) -> Void

    var body: some View {
        Menu {
            Section {
                ForEach(recents.searches, id: \.self) { search in Button(search) { choose(search) } }
            } header: {
                Text("Recent Searches", bundle: .module)
            }
            Button(LocalizedStringResource("Clear Recent Searches", bundle: .module)) { recents.clear() }
        } label: {
            Image(systemName: "magnifyingglass").imageScale(.small)
        }.menuStyle(.button).buttonStyle(.borderless).fixedSize().accessibilityLabel(Text("Recent Searches", bundle: .module))
    }
}
