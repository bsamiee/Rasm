internal import Algorithms
internal import Desktop
internal import Foundation
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private enum GroupKey: Hashable, Sendable {
    case individual(SwitcherCandidate.Target)
    case tab(pid: pid_t, id: String)
    case app(bundleID: String)
    case process(pid_t)
}

enum SwitcherInteraction: Hashable, Sendable {
    case query(String)
    case profile(Int)
    case search
    case navigate(SwitcherNavigation)
    case commit
    case activate(SwitcherCandidate.Target)
    case perform(SystemWindowCommand, on: SwitcherCandidate.Target)
    case cancel
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SwitcherFilter: Hashable, Codable, Sendable {
    // --- [TYPES]

    public enum Condition: String, Codable, Sendable, CaseIterable { case activeApp, activeSpace, activeDisplay, notMinimized, notHidden, notFullscreen }

    public enum Grouping: String, Codable, Sendable, CaseIterable { case window, tab, app }

    // --- [PROPERTIES]

    public var conditions: Set<Condition>
    public var grouping: Grouping
    public var excludedBundleIDs: Set<String>
    public var includeWindowlessApps: Bool

    public init(conditions: Set<Condition> = [], grouping: Grouping = .window, excludedBundleIDs: Set<String> = [], includeWindowlessApps: Bool = false) {
        (self.conditions, self.grouping, self.excludedBundleIDs, self.includeWindowlessApps) = (conditions, grouping, excludedBundleIDs, includeWindowlessApps)
    }
}

public struct SwitcherProfile: Hashable, Codable, Sendable {
    // --- [TYPES]

    public enum Order: String, Codable, Sendable, CaseIterable { case recentlyUsed, spaceOrder, alphabetical, creationOrder }

    // --- [PROPERTIES]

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
    enum ID: Hashable, Sendable { case window(WindowSnapshot.ID), application(pid_t) }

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

struct SwitcherState: Equatable, Sendable {
    // --- [TYPES]

    struct Input: Equatable, Sendable {
        enum Focus: Equatable, Sendable { case navigation(SwitcherHold), search }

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
                ?? groups.indices.map { index in (index, members.intersection(groups[index].members).count) }.max { lhs, rhs in (lhs.1, -lhs.0) < (rhs.1, -rhs.0) }.flatMap { index, overlap in
                    overlap == 0 ? nil : index
                }
        }
    }

    private enum Choice: Equatable, Sendable { case initial, deliberate }

    // --- [PROPERTIES]

    var input: Input
    let displayID: DisplayFrame.ID?
    let profile: SwitcherProfile
    let query: String
    private let groups: [Group]
    private let matches: [SwitcherCandidate]
    private(set) var selectedIndex: Int
    private var choice: Choice

    var id: UInt64 { input.session }
    var items: [SwitcherCandidate] { groups.map(\.representative) }
    var groupCounts: [SwitcherCandidate.ID: Int] { Dictionary(uniqueKeysWithValues: groups.map { group in (group.representative.id, group.count) }) }
    var selectedCandidate: SwitcherCandidate? { groups.dropFirst(selectedIndex).first?.representative }

    // --- [NAVIGATION]

    consuming func navigating(_ step: SwitcherNavigation) -> Self {
        let count = max(1, groups.count)
        selectedIndex =
            switch step {
            case .next, .right, .down: (selectedIndex + 1) % count
            case .previous, .left, .up: (selectedIndex + count - 1) % count
            case .first: 0
            case .last: count - 1
            }
        choice = .deliberate
        return self
    }

    func candidate(_ target: SwitcherCandidate.Target) -> SwitcherCandidate? { matches.first { candidate in candidate.target == target } }

    // --- [PROJECTION]

    init(_ profile: SwitcherProfile, query: String, input: Input, displayID: DisplayFrame.ID?, in desktop: DesktopState, previous: Self? = nil, starting direction: SwitcherNavigation? = nil) {
        let (filter, app, space, display) = (profile.filter, desktop.frontmostPID ?? desktop.focusedWindowID.flatMap { id in desktop.windows[id]?.pid }, desktop.activeSpaceID, desktop.activeDisplayID)
        let owners = Set(desktop.windows.values.map(\.pid))
        let windowless = filter.includeWindowlessApps ? desktop.applications.filter { app in !owners.contains(app.pid) }.map(SwitcherCandidate.application) : []
        let admitted = (desktop.windows.values.map(SwitcherCandidate.window) + windowless).filter { (item: SwitcherCandidate) -> Bool in
            !filter.excludedBundleIDs.contains(item.bundleID)
                && filter.conditions.allSatisfy { (condition: SwitcherFilter.Condition) -> Bool in
                    switch condition {
                    case .activeApp: app.map { active in active == item.pid } ?? true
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
            case .spaceOrder: [KeyPathComparator(\.window?.spaceID)]
            case .alphabetical: [KeyPathComparator(\.appName), KeyPathComparator(\.title)]
            case .creationOrder: [KeyPathComparator(\.window?.creationRank)]
            }
        let ordered = admitted.sorted(using: primary + [KeyPathComparator(\.window?.mruRank), KeyPathComparator(\.window?.id), KeyPathComparator(\.bundleID), KeyPathComparator(\.pid)])
        let ranked = SearchMatcher(query).ranked(ordered) { window in SearchableCandidate(title: window.title, keywords: [window.appName, window.bundleID], subtitle: window.appName) }
        let key = { (item: SwitcherCandidate) -> GroupKey in
            switch (filter.grouping, item.window?.tabGroupID) {
            case (.app, _): item.bundleID.isEmpty ? .process(item.pid) : .app(bundleID: item.bundleID)
            case (.tab, let tab?): .tab(pid: item.pid, id: tab)
            case (.tab, nil), (.window, _): .individual(item.target)
            }
        }
        let sizes = Dictionary(admitted.map { window in (key(window), 1) }, uniquingKeysWith: +)
        let pinned = previous.flatMap { old in old.choice == .deliberate || old.query == query ? old.selectedCandidate?.target : nil }
        let grouped = ranked.grouped(by: key)
        let groups = ranked.uniqued(on: key).map { representative in
            let group = key(representative)
            let members = grouped[group] ?? []
            let primary = members.first { item in item.target == pinned } ?? representative
            return Group(key: group, representative: primary, members: Set(members.map(\.target)), count: sizes[group, default: 1])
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
        selectedIndex = initial ?? surviving ?? first
        choice = previous?.choice ?? .initial
        switch (initial, direction) {
        case (.some, let step?): self = navigating(step)
        case (nil, _), (.some, nil): break
        }
        choice = previous?.choice ?? .initial
    }
}
