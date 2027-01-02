internal import Algorithms
internal import CoreGraphics
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Search
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct MacrosView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let links = session.actionUses.filter(\.isTrigger).grouped(by: \.action)
        VStack(spacing: spacing.section) {
            RadialMenuSettingsView(presentation: .preview)
            PanelSection {
                ForEach(session.store.macros.entries) { entry in
                    let macro = entry.known
                    HStack {
                        Button {
                            session.actions.selectedStep = nil
                            session.navigation.present(.macro(macro.id))
                        } label: {
                            Text(verbatim: macro.name).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                        }.buttonStyle(.plain).help(macro.outline.rows.map { session.title(for: $0.item.known.operation) }.formatted(.list(type: .and)))
                        trigger(for: macro.id, use: links[.sequence(.init(rawValue: macro.id))]?.first)
                    }.lineLimit(1).modifier(Theme.panel.menu.row)
                }
                Button("New macro", systemImage: Theme.panel.symbols.add.name) { session.addMacro(named: String(localized: "New macro")) }.buttonStyle(.menuRow(dismissesPanel: false))
            }
            candidates
            PanelSection { ForEach([Navigation.Page.actions, .presets], id: \.self) { $0.link(in: session) } }
        }
    }

    @ViewBuilder private func trigger(for macro: UUID, use: ActionUse?) -> some View {
        switch use {
        case let use?:
            let binding = use.binding.flatMap { session.store.snapshot[binding: $0] }
            Button {
                switch use.id {
                case .slot(let application, let slot): (session.actions.application, session.actions.selectedSlot) = (application, slot)
                case .row, .step: session.open(use.id)
                }
            } label: {
                switch (use.isBinding, binding) {
                case (true, let row?): TriggerLabel(trigger: row.trigger, modifiers: row.required)
                case (true, nil): Text(use.title)
                case (false, _): Image(systemName: ActionValue.radialMenu.descriptor.symbol).accessibilityLabel(use.title)
                }
            }.buttonStyle(.plain).foregroundStyle(.theme(.secondary)).help(use.title)
        case nil: RecordButton(target: .macro(macro))
        }
    }

    private var candidates: some View {
        let candidates = session.macroCandidates
        return candidates.isEmpty
            ? nil
            : PanelSection(rows: Theme.panel.menu.row) {
                ForEach(candidates, id: \.usage.id) { candidate in
                    HStack {
                        Label(candidate.name, systemImage: "wand.and.stars").lineLimit(1)
                        Spacer()
                        Text(candidate.usage.perDay, format: .number.precision(.fractionLength(0...1))).monospacedDigit().foregroundStyle(.theme(.secondary)).help("Times per day")
                        Button("Make macro", action: candidate.create)
                    }
                }
            }.help("Sequences of bindings you repeat by hand, from \(AppIdentity.displayName) activity. A macro runs each from one trigger.")
    }
}

struct ActionsView: View {
    @Environment(Session.self) private var session
    @State private var query = ""

    var body: some View {
        let uses = session.actionUses.grouped(by: \.kind).mapValues { links in links.uniqued(on: \.destination) }
        let choices = session.actionChoices.grouped(by: \.descriptor.kind)
        let kinds = (ActionValue.catalog.definitions.compactMap(\.kind) + choices.keys + uses.keys).uniqued()
        SearchField("Search actions", text: $query)
        SearchResults(kinds, matching: query) { kind in
            let words = [kind.group.title] + choices[kind, default: []].map { session.title(for: $0) } + uses[kind, default: []].map(\.title)
            return SearchableCandidate(title: String(localized: kind.title), keywords: words.map { String(localized: $0) })
        } content: { matches in
            let (unused, used) = matches.partitioned { uses[$0] != nil }
            let groups = used.grouped(by: \.group)
            query.isEmpty
                ? PanelSection(rows: Theme.panel.menu.row) {
                    Label("Shortcuts and AppleScript", systemImage: "applescript").help("Use Run Action for commands and saved actions, or Run Macro to play all steps.")
                } : nil
            ForEach(ActionValue.Group.allCases, id: \.self) { group in
                groups[group].map { kinds in PanelSection(group.title, rows: Theme.panel.menu.row) { ForEach(kinds) { kind in row(kind, uses: uses[kind, default: []]) } } }
            }
            unused.isEmpty ? nil : PanelSection { UnusedActions(kinds: unused, isOpen: !query.isEmpty) }
            matches.isEmpty ? ContentUnavailableView.search(text: query) : nil
        }
    }

    private func row(_ kind: ActionValue.Kind, uses: [ActionUse]) -> some View {
        let (rows, slots, steps) = (uses.count(where: \.isBinding), uses.count { $0.isTrigger && !$0.isBinding }, uses.count { !$0.isTrigger })
        return DisclosureGroup {
            ForEach(uses) { link in Button(link.title) { session.open(link.id) }.buttonStyle(.menuRow(dismissesPanel: false)) }
        } label: {
            HStack {
                Label(kind.title, systemImage: kind.symbol)
                Spacer()
                Text(uses.count, format: .number).monospacedDigit().foregroundStyle(.theme(.secondary)).help("Used in \(rows) binding rows, \(slots) radial menu slots and \(steps) macro steps.")
            }
        }
    }
}

private struct UnusedActions: View {
    let kinds: [ActionValue.Kind]
    let isOpen: Bool

    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup("Unused actions", isExpanded: isOpen ? .constant(true) : $isExpanded) { ForEach(kinds) { kind in Label(kind.title, systemImage: kind.symbol).modifier(RowMetrics.detail) } }
            .modifier(Theme.panel.menu.row)
    }
}
