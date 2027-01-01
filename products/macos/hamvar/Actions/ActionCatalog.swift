internal import Algorithms
internal import AppKit
internal import CoreHID
internal import CoreTransferable
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import Search
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

struct ActionCatalog: View {
    nonisolated enum Item: String, Codable, Sendable, Transferable {
        case wait = "Wait"
        case onlyIf = "Only if"
        case times = "Repeat"
        case folder = "Folder"
        case value = "Value"

        var symbol: String {
            switch self {
            case .wait: "hourglass"
            case .onlyIf: "line.3.horizontal.decrease.circle"
            case .times: "repeat"
            case .folder: "folder"
            case .value: "slider.horizontal.3"
            }
        }

        static var transferRepresentation: some TransferRepresentation { CodableRepresentation(for: Self.self, contentType: .json).visibility(.ownProcess) }
    }

    enum Tools {
        case flow((Item) -> Void)
        case slot(allowsFolder: Bool, (Item) -> Void)

        var section: (title: LocalizedStringResource, items: [Item], insert: (Item) -> Void) {
            switch self {
            case .flow(let insert): ("Flow", [.wait, .onlyIf, .times], insert)
            case .slot(let allowsFolder, let insert): ("Slot", allowsFolder ? [.folder, .value] : [.value], insert)
            }
        }
    }

    var tools: Tools? = nil
    var excluding: Set<UUID> = []
    let select: (ActionValue) -> Void
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let entries = session.actionChoices.filter { action in
            switch (tools, action) {
            case (.slot, .ring): false
            default: action.canInsert(excluding: excluding)
            }
        }
        ActionSearch(entries) { action in
            SearchableCandidate(title: session.catalogTitle(for: action), keywords: [action.kind.title, action.kind.group.rawValue])
        } results: { matches, matcher in
            let groups = Dictionary(grouping: matches, by: \.kind.group)
            let items = matcher.ranked(tools?.section.items ?? []) { SearchableCandidate(title: $0.rawValue) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: spacing.section) {
                    if matches.isEmpty, items.isEmpty { ContentUnavailableView.search }
                    if let section = tools?.section, !items.isEmpty {
                        PanelSection(section.title) { ForEach(items, id: \.self) { item in Button(item.rawValue, systemImage: item.symbol) { section.insert(item) }.draggable(item) } }
                    }
                    ForEach(ActionValue.Group.allCases, id: \.self) { group in
                        if let actions = groups[group] {
                            PanelSection("\(group.rawValue)") {
                                ForEach(actions, id: \.self) { action in
                                    let title = session.catalogTitle(for: action)
                                    Button(title, systemImage: action.symbol) { select(action) }.draggable(action).help(title)
                                }
                            }
                        }
                    }
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
        }.padding(spacing.lg).frame(width: 220)
    }
}

struct ActionSearch<Entry, Results: View>: View {
    private let index: SearchIndex<Entry>
    private let results: ([Entry], SearchMatcher) -> Results
    @State private var query = ""
    @Environment(\.theme.spacing) private var spacing

    init(_ entries: [Entry], candidate: (Entry) -> SearchableCandidate, @ViewBuilder results: @escaping ([Entry], SearchMatcher) -> Results) {
        index = SearchIndex(entries) { candidate($0) }
        self.results = results
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing.item) {
            SearchField("Search actions", text: $query)
            let matcher = index.matcher(for: query)
            results(index.ranked(matcher) ?? [], matcher)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    var actionChoices: [ActionValue] {
        let settings = store.preferences.windows
        let grid = GridCell(columns: Int(settings.columns), rows: Int(settings.rows))
        let source = KeyboardLayout.InputSource.current?.id ?? KeyboardLayout.InputSource.selectable.first?.id ?? ""
        let keys: [ActionValue] = [
            .key(.init(.special(.escape))), .usage(page: HIDUsage.KeyboardOrKeypadUsage.page, usage: HIDUsage.KeyboardOrKeypadUsage.keyboardEscape.rawValue), .modifiers([.command]), .sticky([.shift]),
            .capsLockLED(true), .text(""), .click(.left), .move(.init(x: store.preferences.input.timing.dragDistance, y: 0)), .scroll(.init(x: 0, y: Motion.pointsPerLine))
        ]
        let open: [ActionValue] = [
            .application(motion.application ?? ""), .file(.homeDirectory), .shortcut(""), .transformSelection(""), .command(""), .inputSource(source),
            .configuration(store.url.deletingPathExtension().lastPathComponent), .message(""), .variable("", 1), .window(.place(.grid(grid)))
        ]
        let urls = URL(string: "https://").map { [ActionValue.url($0)] } ?? []
        let levels = ActionValue.Level.allCases.map { ActionValue.level($0, ActionValue.Level.scale.value(at: 0.5)) }
        let macros = store.preferences.macros.entries.map { ActionValue.sequence($0.id) }
        return (keys + open + urls + levels + actions.catalog + macros).uniqued(on: \.self)
    }

    fileprivate func catalogTitle(for action: ActionValue) -> String {
        switch action {
        case .window(.place(.grid)): action.kind.title
        case .window, .sequence, .connect, .disconnect: title(for: action)
        default: action.kind.title
        }
    }

    func title(for content: Ring.Slot.Content) -> String {
        switch content {
        case .action(let action): title(for: action)
        default: content.title
        }
    }

    func title(for operation: Macro.Step.Operation) -> String {
        switch operation {
        case .action(let action, _, _, _): title(for: action)
        default: operation.title
        }
    }

    func title(for action: ActionValue) -> String {
        switch action {
        case .sequence(let id): return store.preferences.macros.entries[id: id]?.known.name ?? "Missing macro"
        case .connect(let id), .disconnect(let id): return devices.all.first { $0.id.rawValue == id }.map { "\(action.kind.title) \($0.name)" } ?? action.kind.title
        case .usage(let page, let usage): return InputTrigger.key(page: page, usage: usage).title
        case .application(let bundle, let placement):
            let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle).map { FileManager.default.displayName(atPath: $0.path(percentEncoded: false)) } ?? action.title
            return placement.map { "\(name) · \(ActionValue.window(.place($0)).title)" } ?? name
        default: return action.title
        }
    }
}
