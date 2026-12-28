internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import Foundation
internal import Interface
internal import Processes
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct HierarchyCommands: Commands {
    @FocusedValue(\.hierarchy) private var hierarchy

    var body: some Commands {
        CommandMenu("Hierarchy") {
            Button("Find in Loaded Elements") { hierarchy?.find() }.keyboardShortcut("f").disabled(hierarchy == nil)
            Button("Reload Branch") { hierarchy?.inspection.reload() }.keyboardShortcut("r").disabled(hierarchy?.inspection.canReload != true)
        }
    }

    struct Actions {
        let inspection: Inspection
        let find: @MainActor () -> Void
    }
}

struct HierarchyView: View {
    let inspection: Inspection
    @Binding var treeQuery: String
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var phase
    @FocusState private var searchFocused: Bool
    @AccessibilityFocusState(for: .voiceOver) private var spokenRow: Inspection.Row.ID?

    private var query: String { treeQuery.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            treeHeader
            Divider()
            hierarchy
        }.focusedSceneValue(\.hierarchy, HierarchyCommands.Actions(inspection: inspection) { searchFocused = true })
    }

    private var treeHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                switch inspection.root?.snapshot?.role {
                case .application? where inspection.selected == inspection.root?.id: EmptyView()
                default:
                    Button("Application Root", systemImage: "arrow.backward") { inspection.open(inspection.host) }.labelStyle(.iconOnly).disabled(inspection.host == nil || inspection.busy).help(
                        "Return to the application hierarchy")
                }
                VStack(alignment: .leading, spacing: 3) {
                    let process = inspection.host ?? inspection.root?.element.process
                    Text(inspection.application?.displayName ?? process.map { "PID \($0.pid)" } ?? "System scope").font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                    let count = inspection.outline.rows.count
                    Text("\(count) loaded · Limit \(HierarchyCapture.rowLimit)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reload Branch", systemImage: "arrow.clockwise", action: inspection.reload).labelStyle(.iconOnly).help("Capture this branch again").disabled(!inspection.canReload)
                switch inspection.busy {
                case false: Button("Stop Inspecting", action: inspection.stop).keyboardShortcut(.cancelAction).help("Clear the selection, stop following focus and remove highlights (Esc)")
                case true: EmptyView()
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Find in loaded elements", text: $treeQuery).textFieldStyle(.plain).focused($searchFocused)
            }.padding(7).background(.quaternary, in: .rect(cornerRadius: 7))
        }.padding(12)
    }

    private func visibleRows(_ outline: Outline<Inspection.Row>) -> [Outline<Inspection.Row>.Row] {
        switch query {
        case "": return outline.visible(expanded: inspection.expanded)
        case let query:
            let matches = outline.rows.filter { entry in
                switch entry.item.snapshot {
                case let snapshot? where snapshot.canDisclose:
                    snapshot.values.contains { name, value in
                        let text =
                            switch name {
                            case .value: value.string ?? value.scalar?.description
                            default: value.string
                            }
                        return text?.localizedStandardContains(query) == true
                    }
                default: false
                }
            }
            let included = outline.includingAncestors(of: Set(matches.map(\.id)))
            return outline.rows.filter { included.contains($0.id) }
        }
    }

    private var hierarchy: some View {
        let outline = inspection.outline
        let rows = visibleRows(outline)
        let opened: Set<Inspection.Row.ID> =
            switch query {
            case "": inspection.expanded
            default: Set(rows.compactMap(\.parent))
            }
        let scrollTarget = inspection.selected.flatMap { selected in rows.first { $0.id == selected }?.id }
        return ScrollViewReader { scroll in
            List(
                selection: Binding<Inspection.Row.ID?>(get: { inspection.selected }) { selected in
                    switch selected {
                    case inspection.selected: return
                    case nil where !query.isEmpty: return
                    default: inspection.select(selected)
                    }
                }
            ) { ForEach(rows) { entry in row(entry, opened: opened.contains(entry.id)).tag(entry.id) } }.listStyle(.inset).overlay {
                switch rows.isEmpty {
                case true: ContentUnavailableView.search(text: treeQuery)
                case false: EmptyView()
                }
            }.onChange(of: inspection.selected) { _, selected in
                switch selected {
                case .some where !query.isEmpty && scrollTarget == nil: treeQuery = ""
                default: return
                }
            }.onChange(of: scrollTarget, initial: true) { _, selected in
                switch selected {
                case let id?: scroll.scrollTo(id)
                case nil: return
                }
            }.task(id: inspection.directedSelection) { [token = inspection.directedSelection] in
                switch (token, inspection.selected) {
                case (let token?, let id?) where token == inspection.selection:
                    scroll.scrollTo(id)
                    await Task.yield()
                    switch inspection.takeDirection(token) {
                    case let target?: spokenRow = target
                    case nil: break
                    }
                default: break
                }
            }.onChange(of: query) { inspection.endHover() }.onKeyPress(keys: [.leftArrow, .rightArrow], phases: .down, action: navigate).accessibilityLabel("Accessibility hierarchy")
        }
    }

    private func row(_ entry: Outline<Inspection.Row>.Row, opened: Bool) -> some View {
        let labels = entry.item.snapshot?.labels(limit: 80)
        let capture = entry.item.capture
        let removed = inspection.destroyed.contains(entry.item.element)
        let status: LocalizedStringKey? =
            switch entry.item.preview {
            case _ where removed: "Removed"
            case .failure: "Unavailable"
            case _ where capture?.isIncomplete == true: "Partial"
            default: nil
            }
        let link: String? =
            switch entry.item.id.last?.relationship {
            case .focusedUIElement?: "Focus result"
            case _ where entry.item.isLink: "Link to ancestor"
            default: nil
            }
        let metadata = [link, labels?.summary].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
        let receiver = entry.item.element.process.map { "Receiver PID \($0.pid)" }
        let tooltip = [entry.item.location, receiver, labels?.heading, metadata].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n")
        let level = entry.depth + 1
        let disclosureState =
            switch (entry.isBranch, opened) {
            case (true, true): "Level \(level), expanded"
            case (true, false): "Level \(level), collapsed"
            default: "Level \(level)"
            }
        let spoken = [labels?.heading ?? entry.item.location, metadata].filter { !$0.isEmpty }.joined(separator: ", ")
        return HStack(spacing: 6) {
            disclosure(entry, opened: opened, canExpand: !removed)
            VStack(alignment: .leading, spacing: 2) {
                Text(labels?.heading ?? entry.item.location).lineLimit(1)
                switch metadata {
                case "": EmptyView()
                default: Text(metadata).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.accessibilityHidden(true)
            Spacer(minLength: 0)
            status.map { Text($0).font(.caption).foregroundStyle(.secondary) }
            switch capture?.childCount {
            case let count? where count > 0: Text(count, format: .number).font(.caption.monospacedDigit()).foregroundStyle(.secondary).accessibilityLabel("\(count) reported child slots")
            default: EmptyView()
            }
            switch capture?.page {
            case let page? where page.hasMore && opened && query.isEmpty:
                let help =
                    switch inspection.limitReached {
                    case true: "Hierarchy full. Open a branch as the root in Details to continue."
                    case false: "Load the next child page"
                    }
                Button("Load Next Page", systemImage: "arrow.down.circle") { inspection.more(entry.id, from: page.next) }.buttonStyle(.borderless).labelStyle(.iconOnly).disabled(
                    inspection.busy || removed || inspection.limitReached
                ).help(help)
            default: EmptyView()
            }
        }.padding(.leading, min(CGFloat(entry.depth) * 14, 84)).padding(.vertical, 2).contentShape(.rect).help(tooltip).accessibilityElement(children: .contain).accessibilityLabel(spoken)
            .accessibilityValue(disclosureState).accessibilityAction { inspection.select(entry.id) }.accessibilityFocused($spokenRow, equals: entry.id).onHoverIntent(isPaused: phase != .active) {
                inside in inspection.hover(entry.id, inside: inside)
            }
    }

    @ViewBuilder private func disclosure(_ entry: Outline<Inspection.Row>.Row, opened: Bool, canExpand: Bool) -> some View {
        switch (entry.item.ancestor, entry.isBranch) {
        case (let ancestor?, _):
            Button {
                treeQuery = ""
                inspection.direct(ancestor)
            } label: {
                Image(systemName: "arrow.turn.up.left").font(.caption2).foregroundStyle(.secondary).frame(width: 16, height: 18)
            }.buttonStyle(.plain).accessibilityLabel("Go to ancestor")
        case (nil, true) where opened || canExpand:
            let (symbol, label): (String, LocalizedStringKey) =
                switch opened {
                case true: ("chevron.down", "Collapse")
                case false: ("chevron.forward", "Expand")
                }
            Button {
                inspection.toggle(entry.id)
            } label: {
                Image(systemName: symbol).font(.caption2.weight(.bold)).foregroundStyle(.secondary).frame(width: 16, height: 18)
            }.buttonStyle(.plain).disabled(inspection.busy || !query.isEmpty || !opened && inspection.limitReached && entry.item.capture?.page == nil).accessibilityLabel(label)
        default: Color.clear.frame(width: 16, height: 18).accessibilityHidden(true)
        }
    }

    private func navigate(_ press: KeyPress) -> KeyPress.Result {
        let plain = !searchFocused && press.heldModifiers.isEmpty && NSTextInputContext.current?.client.hasMarkedText() != true
        let delta: RovingDelta =
            switch (press.key, layoutDirection) {
            case (.rightArrow, .leftToRight), (.leftArrow, .rightToLeft): .right
            default: .left
            }
        switch (query, inspection.row) {
        case ("", let row?) where plain && !inspection.busy && (delta == .left || !inspection.removed):
            let position = inspection.outline.stepping(delta, from: row.id, expanded: inspection.expanded)
            switch position.current {
            case let id? where id != row.id:
                inspection.select(id)
                return .handled
            case .some where position.expanded != inspection.expanded:
                inspection.toggle(row.id)
                return .handled
            default: return .ignored
            }
        default: return .ignored
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FocusedValues { @Entry var hierarchy: HierarchyCommands.Actions? }

extension ElementSnapshot where Reference == Element {
    var heading: String? {
        switch canDisclose {
        case false: "Content withheld"
        case true: [NSAccessibility.Attribute.title, .description, .identifier, .roleDescription].lazy.compactMap { self.text($0) }.first { !$0.isEmpty } ?? role?.rawValue
        }
    }

    fileprivate func labels(limit: Int) -> (heading: String?, summary: String) {
        func excerpt(_ text: String) -> String {
            let prefix = text.prefix(limit)
            return switch prefix.endIndex {
            case text.endIndex: text
            default: prefix + "…"
            }
        }
        func summary(_ title: String?) -> String {
            let value: String? =
                switch values[.value] {
                case .list(let items): "\(items.count) items"
                case let value?: value.string.map { excerpt($0).debugDescription } ?? value.scalar.map { excerpt($0.description) }
                case nil: nil
                }
            let metadata = [role?.rawValue, subrole?.rawValue, text(.identifier)].compactMap(\.self).filter { !$0.isEmpty && $0 != title }.map(excerpt)
            return (metadata + [value].compactMap(\.self)).joined(separator: " · ")
        }
        let title = heading
        return switch canDisclose {
        case false: (title, "Protected or unavailable")
        case true: (title.map(excerpt), summary(title))
        }
    }
}
