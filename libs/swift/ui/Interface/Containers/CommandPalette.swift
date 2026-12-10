import Accessibility
import AppKit
import Foundation
internal import Search
public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct CommandPalette<ID: Hashable & Sendable, ScopeControl: View>: View {
    // --- [QUERY]

    private enum Query: Equatable {
        case entered(String)
        case scoped(prefix: String?, terms: String)

        init(selecting prefix: String?, terms: String) {
            self = prefix == nil && terms.isEmpty ? .entered(terms) : .scoped(prefix: prefix, terms: terms)
        }

        var text: String {
            get {
                switch self {
                    case .entered(let text), .scoped(_, let text): text
                }
            }
            set {
                guard text != newValue else { return }
                self =
                    switch self {
                        case .scoped(let prefix, _): Self(selecting: prefix, terms: newValue)
                        case .entered: .entered(newValue)
                    }
            }
        }
    }

    @State private var query = Query.entered("")

    private var resolvedQuery: (prefix: String?, terms: Substring) {
        switch query {
            case .scoped(let prefix, let terms):
                return (prefix.flatMap { scopes[$0] == nil ? nil : $0 }, terms[...])
            case .entered(let text):
                let entered = text.drop(while: \.isWhitespace)
                let prefix = scopes.keys.lazy.filter { key in !key.isEmpty && entered.hasPrefix(key) }
                    .max { lhs, rhs in lhs.count < rhs.count }
                return (prefix, entered.dropFirst(prefix?.count ?? 0))
        }
    }

    private var scopeSelection: Binding<String?> {
        Binding(
            get: { resolvedQuery.prefix },
            set: { prefix, transaction in
                let resolved = resolvedQuery
                guard prefix != resolved.prefix else { return }
                if let prefix, prefix.isEmpty || scopes[prefix] == nil { return }
                $query.transaction(transaction).wrappedValue = Query(selecting: prefix, terms: String(resolved.terms))
            },
        )
    }

    // --- [CONTENT]

    private let inventory: CommandInventory<ID>
    private let recents: Binding<[ID]>?
    private let recentLimit: Int
    private let resultLimit: Int?
    private let scopes: [String: Set<ID>]
    private let includes: (InterfaceCommand<ID>) -> Bool
    private let prompt: Text
    private let emptyResults: Text
    private let scopeControl: (Binding<String?>) -> ScopeControl
    private let onDismiss: () -> Void

    @Environment(\.locale) private var locale

    public init(
        _ inventory: CommandInventory<ID>,
        prompt: Text,
        emptyResults: Text,
        recents: Binding<[ID]>? = nil,
        recentLimit: Int = 5,
        resultLimit: Int? = nil,
        scopes: [String: Set<ID>] = [:],
        including includes: @escaping (InterfaceCommand<ID>) -> Bool = { _ in true },
        onDismiss: @escaping () -> Void,
        @ViewBuilder scope: @escaping (Binding<String?>) -> ScopeControl = { _ in EmptyView() },
    ) {
        self.inventory = inventory
        self.prompt = prompt
        self.emptyResults = emptyResults
        self.recents = recents
        self.recentLimit = recentLimit
        self.resultLimit = resultLimit
        self.scopes = scopes
        self.includes = includes
        self.onDismiss = onDismiss
        scopeControl = scope
    }

    public var body: some View {
        let (prefix, terms) = resolvedQuery
        let matcher = SearchMatcher(terms, locale: locale)
        let scope = prefix.flatMap { scopes[$0] }
        let history: [ID] = prefix == nil && matcher.isEmpty ? recents?.wrappedValue ?? [] : []
        let commands = inventory.results(
            matching: matcher,
            recent: history,
            recentLimit: recentLimit,
            limit: resultLimit,
        ) { command in
            (scope?.contains(command.id) ?? true) && includes(command)
        }
        return Results(
            query: $query,
            matcher: matcher,
            inventory: inventory,
            commands: commands,
            eligible: commands.compactMap { command in command.isEnabled ? command.id : nil },
            prompt: prompt,
            emptyResults: emptyResults,
            scopeControl: scopeControl(scopeSelection),
            onDismiss: onDismiss,
            onActivate: { command in
                if let recents {
                    let current = recents.wrappedValue
                    let next = inventory.recording(command.id, in: current, limit: recentLimit)
                    if next != current { recents.wrappedValue = next }
                }
                onDismiss()
                command.perform()
            },
        )
        .onChange(of: prefix) {
            if prefix == nil, case .scoped(.some, let terms) = query {
                query = Query(selecting: nil, terms: terms)
            }
        }
    }

    // --- [RESULTS]

    private struct Results: View {
        // --- [CONTENT]

        @Binding var query: Query
        let matcher: SearchMatcher
        let inventory: CommandInventory<ID>
        let commands: [InterfaceCommand<ID>]
        let eligible: [ID]
        let prompt: Text
        let emptyResults: Text
        let scopeControl: ScopeControl
        let onDismiss: () -> Void
        let onActivate: (InterfaceCommand<ID>) -> Void

        @State private var highlight: ID?
        @State private var pointerRest = PointerRest()
        @State private var position = ScrollPosition(idType: ID.self)
        @FocusState private var searchFocused: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.interfaceTheme) private var theme
        @Environment(\.suppressesPointerHover) private var suppressesPointerHover

        var body: some View {
            VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                TextField(text: $query.text, prompt: prompt) { prompt }
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                    .writingToolsBehavior(.disabled)
                    .accessibilityAddTraits(.isSearchField)
                    .onSubmit {
                        let selected = highlight.flatMap { eligible.contains($0) ? $0 : nil } ?? eligible.first
                        if let selected { run(selected) }
                    }
                    .submitScope()
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        guard isEnabled, press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]), !eligible.isEmpty else { return .ignored }
                        pointerRest.suppress(at: NSEvent.mouseLocation)
                        let next = SelectionNavigation.step(
                            in: eligible,
                            current: highlight,
                            offset: press.key == .upArrow ? -1 : 1,
                            boundary: .wrap,
                        )
                        if let next, let command = inventory[next] {
                            if highlight != next { AccessibilityNotification.Announcement(command.title).post() }
                            reveal(next)
                        }
                        return .handled
                    }
                scopeControl
                if commands.isEmpty {
                    emptyResults.foregroundStyle(.secondary)
                } else {
                    results
                }
            }
            .padding(.all, theme.metrics.contentPadding)
            .background(theme.colors.raisedSurface, in: theme.metrics.surfaceShape)
            .defaultFocus($searchFocused, true)
            .onAppear { searchFocused = true }
            .onExitCommand(perform: onDismiss)
            .onChange(of: query) {
                pointerRest.suppress(at: NSEvent.mouseLocation)
                reveal(eligible.first)
            }
            .onChange(of: eligible, initial: true) {
                if let highlight, eligible.contains(highlight) { return }
                reveal(eligible.first)
            }
        }

        // --- [ROWS]

        private var results: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                    ForEach(commands) { command in
                        Button(role: command.role) {
                            run(command.id)
                        } label: {
                            let emphasis = matcher.emphasis(title: command.title, keywords: command.keywords, subtitle: command.subtitle)
                            let title = emphasized(command.title, ranges: emphasis.title)
                            VStack(alignment: .leading) {
                                if let symbol = command.systemImage {
                                    Label {
                                        title
                                    } icon: {
                                        Image(systemName: symbol)
                                    }
                                } else {
                                    title
                                }
                                if let subtitle = command.subtitle {
                                    emphasized(subtitle, ranges: emphasis.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.all, theme.metrics.contentPadding)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                            .background(
                                highlight == command.id ? theme.colors.accent.opacity(0.17) : .clear,
                                in: theme.metrics.surfaceShape,
                            )
                            .selectionCue(highlight == command.id, in: .rect(cornerRadius: theme.metrics.cornerRadius ?? 6))
                        }
                        .buttonStyle(.plain)
                        .disabled(!command.isEnabled)
                        .onContinuousHover { phase in
                            guard case .active = phase, isEnabled, command.isEnabled, !suppressesPointerHover,
                                pointerRest.accepts(NSEvent.mouseLocation)
                            else { return }
                            highlight = command.id
                        }
                        .id(command.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition($position)
        }

        private func emphasized(_ value: String, ranges: [Range<String.Index>]) -> Text {
            guard !ranges.isEmpty else { return Text(verbatim: value) }
            var text = AttributedString(value)
            for range in ranges {
                if let match = Range(range, in: text) {
                    text[match].inlinePresentationIntent = .stronglyEmphasized
                }
            }
            return Text(text)
        }

        // --- [INTERACTION]

        private func reveal(_ id: ID?) {
            highlight = id
            if let id {
                position.scrollTo(id: id)
            } else {
                position.scrollTo(edge: .top)
            }
        }

        private func run(_ id: ID) {
            guard isEnabled, eligible.contains(id), let command = inventory[id] else { return }
            onActivate(command)
        }
    }
}
