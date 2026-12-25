internal import Algorithms
internal import Desktop
internal import Foundation
internal import OrderedCollections
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct SwitcherFilter: Hashable, Codable, Sendable {
    public enum Condition: String, Codable, Sendable, CaseIterable {
        case activeApp
        case activeSpace
        case activeDisplay
        case notMinimized
        case notHidden
        case notFullscreen
    }

    public enum Grouping: String, Codable, Sendable, CaseIterable {
        case window
        case tab
        case app
    }

    public var conditions: Set<Condition>
    public var grouping: Grouping
    public var excludedBundleIDs: Set<String>
    public var includeWindowlessApps: Bool

    public init(conditions: Set<Condition> = [], grouping: Grouping = .window, excludedBundleIDs: Set<String> = [], includeWindowlessApps: Bool = false) {
        (self.conditions, self.grouping, self.excludedBundleIDs, self.includeWindowlessApps) = (conditions, grouping, excludedBundleIDs, includeWindowlessApps)
    }
}

public struct SwitcherProfile: Hashable, Codable, Sendable {
    public enum Order: String, Codable, Sendable, CaseIterable {
        case recentlyUsed
        case spaceOrder
        case alphabetical
        case creationOrder
    }

    public var slot: Int
    public var title: String
    public var filter: SwitcherFilter
    public var order: Order

    public init(slot: Int, title: String, filter: SwitcherFilter = SwitcherFilter(), order: Order = .recentlyUsed) { (self.slot, self.title, self.filter, self.order) = (slot, title, filter, order) }
}

struct SwitcherApplication: Equatable, Sendable {
    let pid: pid_t
    let name: String
    let bundleID: String
    let isHidden: Bool
    var launchDate: Date?
}

enum SwitcherCandidate: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Sendable {
        case window(WindowSnapshot.ID)
        case application(pid_t)
    }

    enum Target: Hashable, Sendable {
        case window(WindowSnapshot.ID, pid: pid_t, creationRank: Int)
        case application(pid_t, launchDate: Date?)
    }

    case window(WindowSnapshot)
    case application(SwitcherApplication)

    var id: ID {
        switch self {
        case .window(let window): .window(window.id)
        case .application(let app): .application(app.pid)
        }
    }

    var window: WindowSnapshot? {
        switch self {
        case .window(let window): window
        case .application: nil
        }
    }

    var target: Target {
        switch self {
        case .window(let window): .window(window.id, pid: window.pid, creationRank: window.creationRank)
        case .application(let app): .application(app.pid, launchDate: app.launchDate)
        }
    }

    var pid: pid_t {
        switch self {
        case .window(let window): window.pid
        case .application(let app): app.pid
        }
    }

    var recency: Int { window?.mruRank ?? .max }
    var arrival: Int { window?.creationRank ?? .max }
    var space: UInt64 { window?.spaceID.rawValue ?? .max }
    var title: String { window?.title ?? "" }
    var isMinimized: Bool { window?.isMinimized ?? false }
    var appName: String {
        switch self {
        case .window(let window): window.appName
        case .application(let app): app.name
        }
    }

    var bundleID: String {
        switch self {
        case .window(let window): window.bundleID
        case .application(let app): app.bundleID
        }
    }

    var isHidden: Bool {
        switch self {
        case .window(let window): window.isHidden
        case .application(let app): app.isHidden
        }
    }
}

enum SwitcherInteraction: Hashable, Sendable {
    case query(String)
    case columns(Int)
    case profile(Int)
    case search
    case navigate(SwitcherNavigation)
    case commit
    case activate(SwitcherCandidate.Target)
    case perform(SystemWindowCommand, on: SwitcherCandidate.Target)
    case cancel
}

private enum GroupKey: Hashable, Sendable {
    case individual(SwitcherCandidate.Target)
    case tab(pid: pid_t, bundleID: String, id: String)
    case app(bundleID: String)
    case process(pid_t)
}

struct SwitcherState: Equatable, Sendable {
    enum Desktop: Equatable, Sendable {
        case ordinal(Int)
        case fullscreen
    }

    struct Input: Equatable, Sendable {
        enum Focus: Equatable, Sendable {
            case navigation(SwitcherHold)
            case search
        }

        let session: UInt64
        let focus: Focus

        var hold: SwitcherHold? {
            switch focus {
            case .navigation(let hold): hold
            case .search: nil
            }
        }
    }

    private struct Group: Equatable, Sendable {
        let key: GroupKey
        let representative: SwitcherCandidate
        let members: Set<SwitcherCandidate.Target>
        let count: Int

        func successor(in groups: [Self]) -> Int? {
            groups.firstIndex { group in group.members.contains(representative.target) } ?? groups.firstIndex { group in group.key == key }
                ?? groups.enumerated().lazy.compactMap { index, group -> (index: Int, overlap: Int)? in
                    let overlap = members.intersection(group.members).count
                    return overlap > 0 ? (index, overlap) : nil
                }.max { lhs, rhs in lhs.overlap < rhs.overlap }?.index
        }
    }

    private enum Choice: Equatable, Sendable {
        case initial
        case deliberate
    }

    private(set) var input: Input
    let displayID: Display.ID?
    let profile: SwitcherProfile
    let query: String
    private let groups: [Group]
    private let matches: [SwitcherCandidate]
    private let desktops: [Tagged<Space, UInt64>: Int]
    var columns: Int
    private(set) var selectedIndex: Int
    private var choice: Choice

    init(_ profile: SwitcherProfile, query: String, input: Input, displayID: Display.ID?, in desktop: DesktopState, previous: Self? = nil, starting direction: SwitcherNavigation? = nil) {
        let (filter, space, display) = (profile.filter, desktop.activeSpaceID, desktop.activeDisplayID)
        let focused = desktop.focusedWindowID.flatMap { id in desktop.windows[id] }
        let app = desktop.frontmostPID ?? focused?.pid
        let bundle = (focused?.pid == app ? focused?.bundleID : nil) ?? desktop.applications.first { $0.pid == app }?.bundleID
        let owners = filter.includeWindowlessApps ? Set(desktop.windows.values.map(\.pid)) : []
        let windowless = filter.includeWindowlessApps ? desktop.applications.filter { app in !owners.contains(app.pid) }.map(SwitcherCandidate.application) : []
        let admitted = (desktop.windows.values.map(SwitcherCandidate.window) + windowless).filter { (item: SwitcherCandidate) -> Bool in
            !filter.excludedBundleIDs.contains(item.bundleID)
                && filter.conditions.allSatisfy { (condition: SwitcherFilter.Condition) -> Bool in
                    switch condition {
                    case .activeApp: bundle.flatMap { $0.isEmpty ? nil : $0 == item.bundleID } ?? (app == nil || app == item.pid)
                    case .activeSpace: space.map { active in active == item.window?.spaceID } ?? true
                    case .activeDisplay: display.map { active in active == item.window?.displayID } ?? true
                    case .notMinimized: !item.isMinimized
                    case .notHidden: !item.isHidden
                    case .notFullscreen: item.window?.isFullscreen != true
                    }
                }
        }
        let primary: [KeyPathComparator<SwitcherCandidate>] =
            switch profile.order {
            case .recentlyUsed: []
            case .spaceOrder: [KeyPathComparator(\.space)]
            case .alphabetical: [KeyPathComparator(\.appName), KeyPathComparator(\.title)]
            case .creationOrder: [KeyPathComparator(\.arrival)]
            }
        let ordered = admitted.sorted(using: primary + [KeyPathComparator(\.recency), KeyPathComparator(\.window?.id), KeyPathComparator(\.bundleID), KeyPathComparator(\.pid)])
        let ranked = SearchMatcher(query).ranked(ordered) { window in SearchableCandidate(title: window.title, keywords: [window.appName, window.bundleID], subtitle: window.appName) }
        let key = { (item: SwitcherCandidate) -> GroupKey in
            switch (filter.grouping, item.window?.tabGroupID) {
            case (.app, _): item.bundleID.isEmpty ? .process(item.pid) : .app(bundleID: item.bundleID)
            case (.tab, let tab?): .tab(pid: item.pid, bundleID: item.bundleID, id: tab)
            case (.tab, nil), (.window, _): .individual(item.target)
            }
        }
        let sizes = [GroupKey: Int](admitted.lazy.map { (key($0), 1) }, uniquingKeysWith: +)
        let pinned = previous.flatMap { old in old.choice == .deliberate || old.query == query ? old.selectedCandidate?.target : nil }
        let groups = OrderedDictionary(grouping: ranked, by: key).compactMap { group, members in
            let selected = pinned.flatMap { target in members.first { $0.target == target } } ?? members.first
            return selected.map { item in Group(key: group, representative: item, members: Set(members.map(\.target)), count: sizes[group, default: members.count]) }
        }
        let anchor = desktop.focusedWindowID.map(SwitcherCandidate.ID.window) ?? app.map(SwitcherCandidate.ID.application)
        let anchorTarget = ranked.first { item in item.id == anchor }?.target
        let initial = previous == nil ? anchorTarget.flatMap { target in groups.firstIndex { group in group.members.contains(target) } } : nil
        let surviving = previous.flatMap { old in
            old.groups.dropFirst(old.selectedIndex).first.flatMap { group in group.successor(in: groups) }
                ?? old.groups.indices.filter { index in index != old.selectedIndex }.sorted { lhs, rhs in (abs(lhs - old.selectedIndex), -lhs) < (abs(rhs - old.selectedIndex), -rhs) }.firstNonNil {
                    index in old.groups[index].successor(in: groups)
                }
        }
        let first = direction == .previous ? max(0, groups.count - 1) : 0
        (self.input, self.displayID, self.profile, self.query, self.groups, matches) = (input, displayID, profile, query, groups, ranked)
        let columns = previous?.columns ?? desktop.policy.switcherColumns
        self.columns = columns
        selectedIndex = initial.map { index in direction?.destination(from: index, count: groups.count, columns: columns) ?? index } ?? surviving ?? first
        choice = previous?.choice ?? .initial
        let spaces = Dictionary(grouping: desktop.managedSurfaces, by: \.displayUUID).values.filter { spaces in spaces.count > 1 }
        desktops = Dictionary(spaces.flatMap { spaces in spaces.enumerated().map { offset, surface in (surface.spaceID, offset + 1) } }) { first, _ in first }
    }

    var id: UInt64 { input.session }
    var items: [SwitcherCandidate] { groups.map(\.representative) }
    var groupCounts: [SwitcherCandidate.ID: Int] { Dictionary(uniqueKeysWithValues: groups.map { group in (group.representative.id, group.count) }) }
    var selectedCandidate: SwitcherCandidate? { groups.dropFirst(selectedIndex).first?.representative }

    consuming func searching() -> Self {
        input = Input(session: id, focus: .search)
        return self
    }

    consuming func navigating(_ step: SwitcherNavigation) -> Self {
        selectedIndex = step.destination(from: selectedIndex, count: groups.count, columns: columns)
        choice = .deliberate
        return self
    }

    func desktop(of candidate: SwitcherCandidate) -> Desktop? { candidate.window.flatMap { window in window.isFullscreen ? .fullscreen : desktops[window.spaceID].map(Desktop.ordinal) } }

    func candidate(_ target: SwitcherCandidate.Target) -> SwitcherCandidate? { matches.first { candidate in candidate.target == target } }
}
