internal import Algorithms
public import Foundation
internal import OrderedCollections
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum WorkbenchTabKind: String, Codable, Sendable {
    case regular
    case pinned
    case preview
}

public struct WorkbenchTab<Document: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let document: Document
    public let id: Tagged<Self, UUID>
    public let kind: WorkbenchTabKind

    public init(_ document: Document, id: ID = .init(UUID()), kind: WorkbenchTabKind = .regular) { (self.document, self.id, self.kind) = (document, id, kind) }

    func isPinned(in panels: [ID: WorkbenchPaneDescriptor]) -> Bool { kind == .pinned || panels[id]?.isPinned == true }
}

extension WorkbenchTab: Codable where Document: Codable {}

public struct WorkbenchTabGroup<Document: Hashable & Sendable>: Equatable, Sendable {
    private let entries: OrderedDictionary<WorkbenchTab<Document>.ID, WorkbenchTab<Document>>
    private let history: NavigationHistory<WorkbenchTab<Document>.ID>

    public init(_ tabs: [WorkbenchTab<Document>] = [], selected: WorkbenchTab<Document>.ID? = nil) { self.init(tabs, history: NavigationHistory(path: selected.map { [$0] } ?? [])) }

    private init(_ tabs: [WorkbenchTab<Document>], history: NavigationHistory<WorkbenchTab<Document>.ID>, preview: WorkbenchTab<Document>.ID? = nil) {
        let entries = OrderedDictionary(tabs.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let latestPreview = preview ?? entries.values.last { tab in tab.kind == .preview }?.id
        self.init(entries: entries.mapValues { tab in tab.kind == .preview && tab.id != latestPreview ? WorkbenchTab(tab.document, id: tab.id) : tab }, history: history)
    }

    private init(entries: OrderedDictionary<WorkbenchTab<Document>.ID, WorkbenchTab<Document>>, history: NavigationHistory<WorkbenchTab<Document>.ID>) {
        self.entries = entries
        self.history = history.retaining(fallback: entries.keys.first, admitting: entries.keys.contains)
    }

    var ids: [WorkbenchTab<Document>.ID] { entries.keys.elements }
    public var tabs: [WorkbenchTab<Document>] { entries.values.elements }
    public var selected: WorkbenchTab<Document>? { history.path.last.flatMap { entries[$0] } }
    func shift(_ direction: NavigationDirection) -> (tab: WorkbenchTab<Document>.ID, before: WorkbenchTab<Document>.ID?)? {
        switch (history.path.last.flatMap(entries.index(forKey:)), direction) {
        case (let index?, .back) where index > 0: (entries.keys[index], entries.keys[index - 1])
        case (let index?, .forward) where index < entries.count - 1: (entries.keys[index], entries.keys.dropFirst(index + 2).first)
        default: nil
        }
    }

    public subscript(id: WorkbenchTab<Document>.ID) -> WorkbenchTab<Document>? { entries[id] }

    public func selecting(_ id: WorkbenchTab<Document>.ID) -> Self { entries[id] == nil || selected?.id == id ? self : Self(entries: entries, history: history.replacingPath(history.path + [id])) }
    public func stepping(_ direction: NavigationDirection) -> Self? { history.stepping(direction).flatMap { next in next.path.isEmpty ? nil : Self(entries: entries, history: next) } }

    func inserting(_ tab: WorkbenchTab<Document>, before anchor: WorkbenchTab<Document>.ID? = nil, canReplacePreview: (WorkbenchTab<Document>) -> Bool = { _ in false }) -> Self {
        let (prepared, replacement): (Self, Int?) =
            switch (tab.kind, entries.values.first { entry in entry.kind == .preview }) {
            case (.preview, let existing?) where existing.id != tab.id && canReplacePreview(existing): (removing(existing.id), entries.index(forKey: existing.id))
            case (.preview, let existing?) where existing.id != tab.id: (settingKind(.regular, of: existing.id), nil)
            default: (self, nil)
            }
        var updated = prepared.entries
        updated.removeValue(forKey: tab.id)
        let offset = replacement ?? anchor.flatMap(updated.index(forKey:)) ?? updated.count
        updated.updateValue(tab, forKey: tab.id, insertingAt: offset)
        return Self(entries: updated, history: prepared.history).selecting(tab.id)
    }

    func arranging(_ tabs: [WorkbenchTab<Document>]) -> Self {
        let arranged = Self(tabs, history: history)
        return tabs.last { entries[$0.id] == nil }.map { arranged.selecting($0.id) } ?? arranged
    }

    fileprivate func receiving(_ arrivals: [WorkbenchTab<Document>], matching requested: Set<WorkbenchTab<Document>.ID>, before anchor: WorkbenchTab<Document>.ID?) -> Self? {
        let following = anchor.flatMap { anchor in requested.contains(anchor) && entries[anchor] != nil ? entries.keys.drop { $0 != anchor }.first { !requested.contains($0) } : anchor }
        let position: ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination.Position = following.map { .before($0) } ?? .end
        let path = arrivals.map(\.id).drop { $0 == selected?.id }
        let updated = path.isEmpty ? history : history.replacingPath(history.path + path)
        let preview = arrivals.last { $0.kind == .preview }?.id
        return tabs.receiving(arrivals, at: position, matching: requested).map { Self($0, history: updated, preview: preview) }
    }

    func settingKind(_ kind: WorkbenchTabKind, of id: WorkbenchTab<Document>.ID) -> Self {
        entries[id].map { tab in
            let updated = entries.mapValues { entry in
                switch (entry.id == id, kind, entry.kind) {
                case (true, _, _): WorkbenchTab(tab.document, id: id, kind: kind)
                case (false, .preview, .preview): WorkbenchTab(entry.document, id: entry.id)
                default: entry
                }
            }
            return Self(entries: updated, history: history)
        } ?? self
    }

    func closable(besides id: WorkbenchTab<Document>.ID, toward direction: NavigationDirection? = nil, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor] = [:]) -> [WorkbenchTab<Document>] {
        let tabs = entries.values
        return entries.index(forKey: id).map { index in
            let range =
                switch direction {
                case .forward?: index + 1..<tabs.count
                case .back?: 0..<index
                case nil: 0..<tabs.count
                }
            return tabs[range].filter { $0.id != id && !$0.isPinned(in: panels) }
        } ?? []
    }

    func closing(_ id: WorkbenchTab<Document>.ID) -> (tab: WorkbenchTab<Document>, following: WorkbenchTab<Document>.ID?, remaining: Self)? {
        switch entries.index(forKey: id) {
        case let index? where entries.values[index].kind != .pinned: (entries.values[index], entries.keys.dropFirst(index + 1).first, removing(id))
        default: nil
        }
    }

    func removing(_ id: WorkbenchTab<Document>.ID) -> Self { retaining { tab in tab.id != id } }

    func retaining(_ admits: (WorkbenchTab<Document>) -> Bool) -> Self {
        let remaining = entries.filter { _, tab in admits(tab) }
        let selectedID = RovingFocus.reconcile(in: remaining.keys.elements, current: history.path.last, previousOrder: ids)
        let path = selectedID.map { history.path + [$0] } ?? []
        return Self(entries: remaining, history: NavigationHistory(path: path, forward: history.forward))
    }
}

extension WorkbenchTabGroup: Codable where Document: Codable {
    private enum CodingKeys: String, CodingKey {
        case tabs
        case path
        case forward
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let tabs = try fields.decode([WorkbenchTab<Document>].self, forKey: .tabs)
        let path = try fields.decode([WorkbenchTab<Document>.ID].self, forKey: .path)
        let forward = try fields.decode([WorkbenchTab<Document>.ID].self, forKey: .forward)
        self.init(tabs, history: NavigationHistory(path: path, forward: forward))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(tabs, forKey: .tabs)
        try fields.encode(history.path, forKey: .path)
        try fields.encode(history.forward, forKey: .forward)
    }
}

public struct WorkbenchTabLayout<Pane: Hashable & Sendable, Document: Hashable & Sendable>: Equatable, Sendable {
    public enum Destination: Sendable {
        case group(Pane, before: WorkbenchTab<Document>.ID? = nil)
        case split(Pane, beside: Pane, placement: Edge, ratio: Double = 0.5)
    }

    public struct ClosedTab: Equatable, Sendable {
        public let tab: WorkbenchTab<Document>
        public let pane: Pane
        let following: WorkbenchTab<Document>.ID?
        let occurrence = UUID()
    }

    struct Arrangement: Equatable, Sendable {
        let tree: SplitTree<Pane>
        let tabs: [Pane: [WorkbenchTab<Document>.ID]]

        func holdsTheTabs(of other: Self) -> Bool { Set(tabs.values.joined()) == Set(other.tabs.values.joined()) }
    }

    public let window: WorkbenchLayout<Pane>
    public let groups: [Pane: WorkbenchTabGroup<Document>]
    public let closed: [ClosedTab]

    public init?(window: WorkbenchLayout<Pane>, groups: [Pane: WorkbenchTabGroup<Document>]) {
        let mounts = groups.values.flatMap(\.ids)
        switch Set(mounts).count {
        case mounts.count: self.init(admitted: window.replacingTree(window.tree.retaining(groups.keys.contains)), groups: groups, closed: [])
        default: return nil
        }
    }

    public init(pane: Pane, tabs: [WorkbenchTab<Document>] = []) { self.init(admitted: WorkbenchLayout(SplitTree(pane: pane)), groups: [pane: WorkbenchTabGroup(tabs)], closed: []) }

    private init(admitted window: WorkbenchLayout<Pane>, groups: [Pane: WorkbenchTabGroup<Document>], closed: [ClosedTab]) { (self.window, self.groups, self.closed) = (window, groups, closed) }

    public var activeTab: WorkbenchTab<Document>? { window.activePane.flatMap { groups[$0]?.selected } }

    var orderedPanes: [Pane] {
        let leaves = window.tree.leaves
        let hidden = Set(groups.keys).subtracting(leaves).compactMap { pane in groups[pane]?.tabs.first.map { (pane: pane, first: $0.id) } }
        return leaves + hidden.sorted { lhs, rhs in lhs.first < rhs.first }.map(\.pane)
    }

    var orderedTabs: [WorkbenchTab<Document>] { orderedPanes.flatMap { pane in groups[pane]?.tabs ?? [] } }
    var arrangement: Arrangement { Arrangement(tree: window.tree, tabs: groups.mapValues(\.ids)) }

    public func replacingWindow(_ update: WorkbenchLayout<Pane>) -> Self { Self(admitted: update.replacingTree(update.tree.retaining(groups.keys.contains)), groups: groups, closed: closed) }

    public func opening(
        _ tab: WorkbenchTab<Document>, in pane: Pane, canReplacePreview: (WorkbenchTab<Document>) -> Bool = { _ in false }, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }
    ) -> Self {
        switch (owner(of: tab.id), groups[pane]) {
        case (let owner?, _): showing(owner.group.selecting(tab.id), in: owner.pane, allows: allowsSplit) ?? self
        case (nil, let group?): showing(group.inserting(tab, canReplacePreview: canReplacePreview), in: pane, allows: allowsSplit) ?? self
        case (nil, nil): self
        }
    }

    public func selecting(_ tab: WorkbenchTab<Document>.ID, in pane: Pane, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }) -> Self {
        groups[pane].flatMap { group in group[tab].flatMap { _ in showing(group.selecting(tab), in: pane, allows: allowsSplit) } } ?? self
    }

    public func closing(_ tab: WorkbenchTab<Document>.ID, in pane: Pane, remembering limit: Int? = nil) -> Self {
        groups[pane]?.closing(tab).map { entry, following, remaining in
            let remembered = (closed + [ClosedTab(tab: entry, pane: pane, following: following)]).suffix(max(0, limit ?? 20))
            return Self(admitted: window, groups: groups.merging([pane: remaining]) { _, updated in updated }, closed: Array(remembered))
        } ?? self
    }

    public func reopening(ratio: Double = 0.5, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }) -> Self? {
        closed.last.flatMap { entry in
            (groups[entry.pane] == nil ? window.activePane : entry.pane).flatMap { pane in
                groups[pane].flatMap { group in showing(group.inserting(entry.tab, before: entry.following), in: pane, ratio: ratio, allows: allowsSplit) }
            }
        }
    }

    public func settingKind(_ kind: WorkbenchTabKind, of tab: WorkbenchTab<Document>.ID, in pane: Pane) -> Self {
        groups[pane].map { group in Self(admitted: window, groups: groups.merging([pane: group.settingKind(kind, of: tab)]) { _, updated in updated }, closed: closed) } ?? self
    }

    public func stepping(_ direction: NavigationDirection, in pane: Pane, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }) -> Self? {
        groups[pane]?.stepping(direction).flatMap { group in showing(group, in: pane, allows: allowsSplit) }
    }

    public func moving(_ tab: WorkbenchTab<Document>.ID, to destination: Destination, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }) -> Self {
        switch destination {
        case .group(let pane, let anchor): return anchor == tab ? self : moving([tab], into: pane, before: anchor, allowsSplit: allowsSplit)
        case .split(let pane, let target, let placement, let ratio) where groups[pane] == nil && !window.tree.isEmpty:
            return owner(of: tab).map { source in
                let tree = window.tree.inserting(pane, relativeTo: target, placement: placement, ratio: ratio, allows: allowsSplit)
                let updates = [source.pane: source.group.removing(tab), pane: WorkbenchTabGroup([source.entry])]
                return tree == window.tree ? self : Self(admitted: window.replacingTree(tree, activating: pane), groups: groups.merging(updates) { _, updated in updated }, closed: closed)
            } ?? self
        case .split: return self
        }
    }

    func moving(_ tabs: [WorkbenchTab<Document>.ID], into pane: Pane, before anchor: WorkbenchTab<Document>.ID?, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }) -> Self {
        let moved = Set(tabs)
        let sources = tabs.compactMap(owner)
        return groups[pane]?.receiving(sources.map(\.entry), matching: moved, before: anchor).map { filled in
            let shown = activated(pane, allows: allowsSplit)
            let vacated = Set(sources.map(\.pane))
            let next = groups.mapKeyedValues { id, group in id == pane ? filled : vacated.contains(id) ? group.retaining { !moved.contains($0.id) } : group }
            return shown.activePane == pane ? Self(admitted: shown, groups: next, closed: closed) : self
        } ?? self
    }

    public func retainingDocuments(_ admits: (Document) -> Bool) -> Self {
        Self(admitted: window, groups: groups.mapValues { group in group.retaining { tab in admits(tab.document) } }, closed: closed.filter { admits($0.tab.document) })
    }

    func restoring(_ arrangement: Arrangement) -> Self {
        arrangement.tree.leaves.first(where: { arrangement.tabs[$0] != nil }).map { refuge in
            let present = orderedPanes.flatMap { pane in (groups[pane]?.tabs ?? []).map { (pane: pane, tab: $0) } }
            let known = Set(arrangement.tabs.values.joined())
            let opened = Dictionary(grouping: present.filter { !known.contains($0.tab.id) }) { arrangement.tabs[$0.pane] == nil ? refuge : $0.pane }
            let indexed = present.keyed(by: \.tab.id)
            let restored = arrangement.tabs.mapKeyedValues { pane, ids in (groups[pane] ?? WorkbenchTabGroup()).arranging(ids.compactMap { indexed[$0]?.tab } + (opened[pane]?.map(\.tab) ?? [])) }
            let arrived = arrangement.tree.visiblePanes.first { pane in restored[pane]?.selected.map { indexed[$0.id]?.pane != pane } == true }
            return Self(admitted: window.replacingTree(arrangement.tree, activating: arrived), groups: restored, closed: closed)
        } ?? self
    }

    func owner(of tab: WorkbenchTab<Document>.ID) -> (pane: Pane, group: WorkbenchTabGroup<Document>, entry: WorkbenchTab<Document>)? {
        groups.firstNonNil { pane, group in group[tab].map { (pane, group, $0) } }
    }

    private func activated(_ pane: Pane, ratio: Double = 0.5, allows: (Pane, Edge) -> Bool) -> WorkbenchLayout<Pane> {
        window.replacingTree(window.tree.revealing(pane, beside: window.activePane, ratio: ratio, allows: allows), activating: pane)
    }

    private func showing(_ group: WorkbenchTabGroup<Document>, in pane: Pane, ratio: Double = 0.5, allows: (Pane, Edge) -> Bool) -> Self? {
        let shown = activated(pane, ratio: ratio, allows: allows)
        return shown.activePane == pane ? Self(admitted: shown, groups: groups.merging([pane: group]) { _, updated in updated }, closed: closed.filter { group[$0.tab.id] == nil }) : nil
    }
}

extension WorkbenchTabLayout: Codable where Pane: Codable, Document: Codable {
    private enum CodingKeys: String, CodingKey {
        case window
        case groups
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let window = try fields.decode(WorkbenchLayout<Pane>.self, forKey: .window)
        let groups = try fields.decode([Pane: WorkbenchTabGroup<Document>].self, forKey: .groups)
        self =
            switch Self(window: window, groups: groups) {
            case let restored?: restored
            case nil: throw DecodingError.dataCorruptedError(forKey: .groups, in: fields, debugDescription: "A tab presentation belongs to more than one group.")
            }
    }
}
