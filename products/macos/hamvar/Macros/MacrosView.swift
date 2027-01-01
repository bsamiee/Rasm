internal import Algorithms
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Search
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MacrosView: View {
    var page: Navigation.Page = .macros
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        VStack(spacing: spacing.section) {
            switch page {
            case .actions: actions
            case .presets: Presets()
            default:
                RingView()
                macros
                candidates
                PanelSection {
                    Button("Actions", systemImage: "slider.horizontal.3") { session.navigation.show(.actions) }
                    Button("Presets", systemImage: "books.vertical") { session.navigation.show(.presets) }
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
        }
    }

    private var macros: some View {
        let links = Dictionary(grouping: session.actionUses.filter(\.isTrigger), by: \.action)
        return PanelSection("Macros") {
            ForEach(session.store.preferences.macros.entries) { entry in
                let macro = entry.known
                HStack {
                    Button(macro.name) {
                        session.actions.selectedStep = nil
                        session.navigation.present(.macro(macro.id))
                    }.help(macro.outline.rows.map { session.title(for: $0.item.known.operation) }.joined(separator: " → "))
                    Spacer()
                    if let link = links[.sequence(macro.id)]?.first { Button(link.title) { session.open(link.id) }.foregroundStyle(.secondary) } else { RecordButton(target: .macro(macro.id)) }
                }.lineLimit(1).panelRow()
            }
            Button("New macro", systemImage: "plus") { session.add(Macro(name: "New macro")) }.buttonStyle(.menuRow(dismissesPanel: false))
        }
    }

    @ViewBuilder private var candidates: some View {
        let entries = session.macroCandidates
        if !entries.isEmpty {
            PanelSection("Repeated together") {
                ForEach(entries) { candidate in
                    HStack {
                        let rows = candidate.rows.compactMap { session.store.preferences.bindings[row: $0] }
                        Label(rows.map(\.title).joined(separator: " → "), systemImage: "wand.and.stars").lineLimit(1)
                        Spacer()
                        Text(candidate.perDay, format: .number.precision(.fractionLength(0...1))).monospacedDigit().foregroundStyle(.secondary).help("Times per day")
                        Button("Make macro") { session.makeMacro(from: candidate) }
                    }.panelRow()
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        let uses = Dictionary(grouping: session.actionUses, by: \.kind).mapValues { $0.uniqued(on: \.destination) }
        let choices = session.actionChoices
        let names = Dictionary(grouping: choices, by: \.kind)
        let registered = choices.map(\.kind) + [.sequence, .connect, .disconnect]
        let kinds = (registered + uses.keys).uniqued(on: \.id)
        ActionSearch(kinds) { kind in
            let labels = names[kind, default: []].map { session.title(for: $0) }
            let origins = uses[kind, default: []].map(\.title)
            return SearchableCandidate(title: kind.title, keywords: [kind.group.rawValue] + labels + origins)
        } results: { matches, matcher in
            let (used, unused) = matches.partitioned { uses[$0] == nil }
            if matcher.isEmpty { Label("Shortcuts and AppleScript", systemImage: "applescript").help("Use Run Action for commands and saved actions, or Run Macro to play all steps.").panelRow() }
            ForEach(ActionValue.Group.allCases, id: \.self) { group in
                let present = used.filter { $0.group == group }
                if !present.isEmpty {
                    PanelSection("\(group.rawValue)") {
                        ForEach(present) { kind in
                            let links = uses[kind, default: []]
                            DisclosureGroup {
                                ForEach(links) { link in Button(link.title) { session.open(link.id) }.panelRow(.detail) }
                            } label: {
                                HStack {
                                    Label(kind.title, systemImage: kind.symbol)
                                    Spacer()
                                    let rows = Set(links.compactMap(\.binding)).count
                                    let steps = links.count { !$0.isTrigger }
                                    let slots = links.count { $0.isTrigger && !$0.isBinding }
                                    Text(rows + slots + steps, format: .number).foregroundStyle(.secondary).monospacedDigit().help("Binding rows \(rows) · Ring slots \(slots) · Macro steps \(steps)")
                                }
                            }.panelRow()
                        }
                    }
                }
            }
            if !unused.isEmpty {
                PanelSection {
                    let rows = ForEach(unused) { kind in Label(kind.title, systemImage: kind.symbol).panelRow(.detail) }
                    if matcher.isEmpty { DisclosureGroup("Unused actions") { rows }.panelRow() } else { rows }
                }
            }
            if matches.isEmpty { ContentUnavailableView.search }
        }
    }
}
