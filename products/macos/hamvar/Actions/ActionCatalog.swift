internal import Algorithms
internal import Applications
internal import CasePaths
internal import CoreTransferable
internal import Desktop
internal import Files
internal import Foundation
internal import InputMapping
internal import Interface
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

enum CatalogEntry {
    case actions([ActionValue])
    case items([ActionCatalog.Item])
}

struct ActionCatalog: View {
    nonisolated enum Item: Codable, Hashable, Sendable, Transferable {
        case wait, onlyIf, times, submenu, value

        var label: (title: LocalizedStringResource, symbol: String) {
            switch self {
            case .wait: ("Wait", "hourglass")
            case .onlyIf: ("Only if", "line.3.horizontal.decrease.circle")
            case .times: ("Repeat", "repeat")
            case .submenu: ("Submenu", "menucard")
            case .value: ("Value", "slider.horizontal.3")
            }
        }

        static var transferRepresentation: some TransferRepresentation { CodableRepresentation(for: Self.self, contentType: .json).visibility(.ownProcess) }
    }

    struct Tools {
        fileprivate let root: Entry
        fileprivate let insert: (Item) -> Void

        private static func section(_ id: Entry.ID, _ title: LocalizedStringResource, _ items: [Item]) -> Entry {
            Entry(
                id: id, title: title,
                children: items.map { item in
                    let label = item.label
                    return Entry(id: .item(item), title: label.title, symbol: label.symbol)
                })
        }

        static func flow(_ insert: @escaping (Item) -> Void) -> Self { Self(root: section(.flow, "Flow", [.wait, .onlyIf, .times]), insert: insert) }
        static func slot(_ insert: @escaping (Item) -> Void) -> Self { Self(root: section(.slot, "Slot", [.submenu, .value]), insert: insert) }
    }

    fileprivate struct Entry: Identifiable {
        enum ID: Hashable, Sendable {
            case flow, slot
            case group(ActionValue.Group)
            case item(Item)
            case action(ActionValue)
        }

        let id: ID
        let title: LocalizedStringResource
        var symbol: String?
        var children: [Self]?
    }

    var tools: Tools? = nil
    var excluding: Set<UUID> = []
    let select: (ActionValue) -> Void
    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        let offered = session.actionChoices.filter { action in action[case: \.sequence].map { excluding.contains($0.rawValue) } != true && (action != .radialMenu || tools?.root.id != .slot) }
        let entries = offered.map { action in
            let descriptor = action.descriptor
            return (group: descriptor.kind.group, item: Entry(id: .action(action), title: descriptor.label(session), symbol: descriptor.symbol))
        }
        let groups = Dictionary(grouping: entries, by: \.group)
        let sections = ActionValue.Group.allCases.compactMap { group in groups[group].map { Entry(id: .group(group), title: group.title, children: $0.map(\.item)) } }
        let roots = [tools?.root].compactMap(\.self) + sections
        SearchPicker("Actions", roots, children: \.children, selection: .init(onSelect: insert)) { entry in
            PickerOption(entry.title.resolved(in: locale), icon: entry.symbol.map { .system($0) }) { label in
                switch entry.id {
                case .item(let item): label.draggable(item)
                case .action(let action): label.draggable(action)
                case .flow, .slot, .group: label
                }
            }
        }.searchPickerStyle(.inline(isExpanded: true)).transformEnvironment(\.searchPickerMetrics) { $0.maximumHeight = .infinity }.padding(theme.spacing.lg).frame(width: theme.panels.sidebarWidth)
    }

    private func insert(_ id: Entry.ID) {
        let perform: (() -> Void)? =
            switch id {
            case .item(let item): { tools?.insert(item) }
            case .action(let action): { select(action) }
            case .flow, .slot, .group: nil
            }
        perform?()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func catalogDrop(_ receive: @escaping (CatalogEntry) -> Void) -> some View {
        dropDestination(for: ActionValue.self, isEnabled: true) { actions, _ in receive(.actions(actions)) }.dropDestination(for: ActionCatalog.Item.self, isEnabled: true) { items, _ in
            receive(.items(items))
        }
    }
}

extension Session {
    var placementGrid: GridCell {
        let settings = store.windows
        return GridCell(columns: Int(settings.columns), rows: Int(settings.rows))
    }

    var shortcuts: Applications.Shortcuts { .init(shutDownWithin: devices.timing.request) }

    func configuration(for reference: URL?) -> URL? {
        reference.flatMap { url in
            switch url.scheme {
            case .some: return url
            case nil:
                let matches = store.documents.filter { $0.name == url.path(percentEncoded: false) }
                return switch matches.count {
                case 1: matches.first?.url
                default: nil
                }
            }
        }
    }

    var actionChoices: [ActionValue] {
        let favorite = store.devices.favorite
        let choices = ActionValue.catalog.definitions.flatMap { $0.choices(self) }
        let (others, preferred) = choices.partitioned { action in (action[case: \.connect] ?? action[case: \.disconnect]).map { $0 == favorite } == true }
        return preferred + others
    }

    func title(for action: ActionValue) -> LocalizedStringResource { action.descriptor.name(self) }

    func title(for content: SlotContent) -> String { content[case: \.action].map { String(localized: title(for: $0)) } ?? content.label.title }

    func title(for operation: Macro<ActionValue, ActionConcurrencyPolicy>.Step.Operation) -> String {
        operation[case: \.action].map { String(localized: title(for: $0.0.action)) } ?? operation.label.title
    }
}
