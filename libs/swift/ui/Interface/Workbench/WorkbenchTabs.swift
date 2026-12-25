internal import Algorithms
internal import Encoding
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
    public let id: Tagged<Self, UUID>
    public let document: Document
    public let kind: WorkbenchTabKind

    public init(_ document: Document, id: ID = ID(), kind: WorkbenchTabKind = .regular) {
        self.id = id
        self.document = document
        self.kind = kind
    }
}

extension WorkbenchTab: Codable where Document: Codable {}

public struct WorkbenchTabGroup<Document: Hashable & Sendable>: Equatable, Sendable {
    private let entries: OrderedDictionary<WorkbenchTab<Document>.ID, WorkbenchTab<Document>>
    private let history: NavigationHistory<WorkbenchTab<Document>.ID>

    public init(_ tabs: [WorkbenchTab<Document>] = [], selected: WorkbenchTab<Document>.ID? = nil) {
        let entries = OrderedDictionary(tabs.map { tab in (tab.id, tab) }, uniquingKeysWith: { first, _ in first })
        let latestPreview = entries.values.last { tab in tab.kind == .preview }?.id
        self.init(
            entries: entries.mapValues { tab in tab.kind == .preview && tab.id != latestPreview ? WorkbenchTab(tab.document, id: tab.id) : tab },
            history: NavigationHistory(path: selected.map { [$0] } ?? []))
    }

    private init(entries: OrderedDictionary<WorkbenchTab<Document>.ID, WorkbenchTab<Document>>, history: NavigationHistory<WorkbenchTab<Document>.ID>) {
        self.entries = entries
        let retained = history.path.filter(entries.keys.contains)
        let path = retained.isEmpty ? Array(entries.keys.prefix(1)) : retained.chunked(by: ==).compactMap(\.first)
        let following = Array(path.suffix(1)) + history.forward.filter(entries.keys.contains)
        self.history = NavigationHistory(path: path, forward: following.chunked(by: ==).dropFirst().compactMap(\.first))
    }

    public var tabs: [WorkbenchTab<Document>] { Array(entries.values) }
    public var selected: WorkbenchTab<Document>? { history.path.last.flatMap { entries[$0] } }
    public subscript(id: WorkbenchTab<Document>.ID) -> WorkbenchTab<Document>? { entries[id] }

    func closable(besides id: WorkbenchTab<Document>.ID, following: Bool = false) -> [WorkbenchTab<Document>] {
        (following ? Array(tabs.drop { $0.id != id }) : tabs).filter { tab in tab.id != id && tab.kind != .pinned }
    }

    public func selecting(_ id: WorkbenchTab<Document>.ID) -> Self { entries[id] == nil || selected?.id == id ? self : Self(entries: entries, history: history.replacingPath(history.path + [id])) }

    public func stepping(_ direction: NavigationDirection) -> Self? { history.stepping(direction).flatMap { next in next.path.isEmpty ? nil : Self(entries: entries, history: next) } }

    func inserting(_ tab: WorkbenchTab<Document>, before anchor: WorkbenchTab<Document>.ID?, replacingPreview: Bool) -> Self {
        let prepared: Self =
            switch (tab.kind, entries.values.first { entry in entry.kind == .preview }) {
            case (.preview, let existing?) where existing.id != tab.id && replacingPreview: removing(existing.id)
            case (.preview, let existing?) where existing.id != tab.id: settingKind(.regular, of: existing.id)
            default: self
            }
        let retained = prepared.entries.filter { id, _ in id != tab.id }
        let rawOffset = anchor.flatMap(retained.index(forKey:)) ?? (!replacingPreview ? nil : anchor.flatMap(entries.index(forKey:))) ?? retained.count
        let offset = min(max(0, rawOffset), retained.count)
        let updated = OrderedDictionary(uniqueKeysWithValues: Array(retained.prefix(offset)) + [(tab.id, tab)] + Array(retained.dropFirst(offset)))
        return Self(entries: updated, history: prepared.history).selecting(tab.id)
    }

    func arranging(_ tabs: [WorkbenchTab<Document>]) -> Self {
        let arranged = Self(entries: OrderedDictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), history: history)
        return tabs.last { entries[$0.id] == nil }.map { arranged.selecting($0.id) } ?? arranged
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

    func removing(_ id: WorkbenchTab<Document>.ID) -> Self { retaining { tab in tab.id != id } }

    func retaining(_ admits: (WorkbenchTab<Document>) -> Bool) -> Self {
        let remaining = entries.filter { _, tab in admits(tab) }
        let position = selected.flatMap { tab in entries.index(forKey: tab.id) } ?? 0
        let selectedID = selected.flatMap { tab in remaining[tab.id]?.id } ?? (remaining.isEmpty ? nil : remaining.keys[min(position, remaining.count - 1)])
        let filteredPath = history.path.filter(remaining.keys.contains)
        let path = selectedID.map { id in filteredPath.last == id ? filteredPath : filteredPath + [id] } ?? []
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
        self = Self(entries: Self(tabs).entries, history: NavigationHistory(path: path, forward: forward))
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
        case split(Pane, beside: Pane, placement: Edge)
    }

    public struct ClosedTab: Equatable, Sendable {
        public let tab: WorkbenchTab<Document>
        public let pane: Pane
        let following: WorkbenchTab<Document>.ID?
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
        let mounts = groups.values.flatMap { group in group.tabs.map(\.id) }
        switch (mounts.count, Set(mounts).count) {
        case (let count, let unique) where count == unique: self.init(admitted: window, groups: groups, closed: [])
        default: return nil
        }
    }

    public init(pane: Pane, tabs: [WorkbenchTab<Document>] = []) { self.init(admitted: WorkbenchLayout(SplitTree(pane: pane)), groups: [pane: WorkbenchTabGroup(tabs)], closed: []) }

    private init(admitted window: WorkbenchLayout<Pane>, groups: [Pane: WorkbenchTabGroup<Document>], closed: [ClosedTab]) {
        self.window = window.replacingTree(window.tree.retaining { groups[$0] != nil })
        self.groups = groups
        self.closed = closed.filter { entry in !groups.values.contains { $0[entry.tab.id] != nil } }
    }

    public func replacingWindow(_ update: WorkbenchLayout<Pane>) -> Self { Self(admitted: update, groups: groups, closed: closed) }

    public func opening(_ tab: WorkbenchTab<Document>, in pane: Pane, canReplacePreview: (WorkbenchTab<Document>) -> Bool = { _ in false }) -> Self {
        switch (owner(of: tab.id), groups[pane]) {
        case (let owner?, _): return selecting(tab.id, in: owner)
        case (nil, let group?):
            let replaced = tab.kind == .preview ? group.tabs.first { preview in preview.kind == .preview && canReplacePreview(preview) }?.id : nil
            return updating(group.inserting(tab, before: replaced, replacingPreview: replaced != nil), in: pane, activating: true)
        case (nil, nil): return self
        }
    }

    public func selecting(_ tab: WorkbenchTab<Document>.ID, in pane: Pane) -> Self {
        groups[pane].flatMap { group in group[tab].map { _ in updating(group.selecting(tab), in: pane, activating: true) } } ?? self
    }

    public func closing(_ tab: WorkbenchTab<Document>.ID, in pane: Pane, remembering limit: Int = 20) -> Self {
        groups[pane].flatMap { group in
            group[tab].flatMap { entry in
                let following = group.tabs.drop { $0.id != tab }.dropFirst().first?.id
                let remembered = (closed + [ClosedTab(tab: entry, pane: pane, following: following)]).suffix(max(0, limit))
                return entry.kind == .pinned ? nil : Self(admitted: window, groups: groups.merging([pane: group.removing(tab)]) { _, updated in updated }, closed: Array(remembered))
            }
        } ?? self
    }

    public func reopening() -> Self? {
        closed.last.flatMap { entry in
            (groups[entry.pane] == nil ? window.activePane : entry.pane).flatMap { pane in
                groups[pane].map { group in updating(group.inserting(entry.tab, before: entry.following, replacingPreview: false), in: pane, activating: true) }
            }
        }
    }

    public func settingKind(_ kind: WorkbenchTabKind, of tab: WorkbenchTab<Document>.ID, in pane: Pane) -> Self {
        groups[pane].map { group in updating(group.settingKind(kind, of: tab), in: pane, activating: false) } ?? self
    }

    public func stepping(_ direction: NavigationDirection, in pane: Pane) -> Self? { groups[pane]?.stepping(direction).map { updating($0, in: pane, activating: true) } }

    public func moving(_ tab: WorkbenchTab<Document>.ID, to destination: Destination, allowsSplit: (Pane, Edge) -> Bool = { _, _ in true }) -> Self {
        switch (owner(of: tab), destination) {
        case (let source?, .group(let pane, let anchor)):
            let target = groups[pane]
            return switch (groups[source], target, anchor == tab || anchor.map { target?[$0] == nil } == true) {
            case (let origin?, let target?, false):
                origin[tab].map { entry in
                    let retained = source == pane ? groups : groups.merging([source: origin.removing(tab)]) { _, updated in updated }
                    let moved = target.inserting(entry, before: anchor, replacingPreview: false)
                    let window = activated(pane, allows: allowsSplit)
                    return window.activePane == pane ? Self(admitted: window, groups: retained.merging([pane: moved]) { _, updated in updated }, closed: closed) : self
                } ?? self
            default: self
            }
        case (let source?, .split(let pane, let target, let placement)):
            let tree = window.tree.inserting(pane, relativeTo: target, placement: placement, allows: allowsSplit)
            return switch (groups[pane], groups[source], tree != window.tree) {
            case (nil, let origin?, true) where window.tree.contains(target):
                origin[tab].map { entry in
                    let moved = groups.merging([source: origin.removing(tab), pane: WorkbenchTabGroup([entry])]) { _, updated in updated }
                    return Self(admitted: window.replacingTree(tree, activating: pane), groups: moved, closed: closed)
                } ?? self
            default: self
            }
        case (nil, _): return self
        }
    }

    public func retainingDocuments(_ admits: (Document) -> Bool) -> Self {
        Self(admitted: window, groups: groups.mapValues { group in group.retaining { tab in admits(tab.document) } }, closed: closed.filter { admits($0.tab.document) })
    }

    var arrangement: Arrangement { Arrangement(tree: window.tree, tabs: groups.mapValues { group in group.tabs.map(\.id) }) }

    func restoring(_ arrangement: Arrangement) -> Self {
        let present = groups.values.flatMap(\.tabs)
        let known = Set(arrangement.tabs.values.joined())
        let refuge = arrangement.tree.leaves.first { arrangement.tabs[$0] != nil }
        let opened = Dictionary(grouping: present.filter { !known.contains($0.id) }) { tab in owner(of: tab.id).flatMap { arrangement.tabs[$0] == nil ? nil : $0 } ?? refuge }
        let restored = Dictionary(
            uniqueKeysWithValues: arrangement.tabs.map { pane, ids in
                (pane, (groups[pane] ?? WorkbenchTabGroup()).arranging(ids.compactMap { id in present.first { $0.id == id } } + (opened[pane] ?? [])))
            })
        let arrived = arrangement.tree.visiblePanes.first { pane in restored[pane]?.selected.map { owner(of: $0.id) != pane } == true }
        return refuge == nil ? self : Self(admitted: window.replacingTree(arrangement.tree, activating: arrived), groups: restored, closed: closed)
    }

    func owner(of tab: WorkbenchTab<Document>.ID) -> Pane? { groups.first { _, group in group[tab] != nil }?.key }

    private func activated(_ pane: Pane, allows: (Pane, Edge) -> Bool = { _, _ in true }) -> WorkbenchLayout<Pane> {
        window.replacingTree(window.tree.revealing(pane, beside: window.activePane, allows: allows), activating: pane)
    }

    private func updating(_ group: WorkbenchTabGroup<Document>, in pane: Pane, activating shouldActivate: Bool) -> Self {
        Self(admitted: shouldActivate ? activated(pane) : window, groups: groups.merging([pane: group]) { _, updated in updated }, closed: closed)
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
