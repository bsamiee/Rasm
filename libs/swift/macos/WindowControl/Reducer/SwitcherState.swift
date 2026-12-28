internal import Algorithms
internal import CasePaths
internal import Desktop
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SwitcherFilter: Hashable, Codable, Sendable {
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

    public var conditions: Set<Condition> = []
    public var grouping: Grouping = .window
    public var excludedBundleIDs: Set<String> = []
    public var includeWindowlessApps: Bool = false
}

@MemberwiseInit(.public) public struct SwitcherProfile: Hashable, Codable, Sendable {
    public enum Order: String, Codable, Sendable, CaseIterable {
        case recentlyUsed
        case spaceOrder
        case alphabetical
        case creationOrder
    }

    public var slot: Int
    public var title: String
    public var filter: SwitcherFilter = SwitcherFilter()
    public var order: Order = .recentlyUsed
}

struct SwitcherApplication: Equatable, Sendable {
    let pid: pid_t
    let name: String
    let bundleID: String
    let isHidden: Bool
    var launchDate: Date?
    var process: ProcessInstance?
}

@CasePathable @dynamicMemberLookup enum SwitcherCandidate: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Sendable {
        case window(WindowSnapshot.ID)
        case application(pid_t)
    }

    enum Target: Hashable, Sendable {
        case window(WindowSnapshot.ID, pid: pid_t, creationRank: Int)
        case application(pid_t, started: Date?)
    }

    case window(WindowSnapshot)
    case application(SwitcherApplication)

    var id: ID {
        switch self {
        case .window(let window): .window(window.id)
        case .application(let app): .application(app.pid)
        }
    }

    var target: Target {
        switch self {
        case .window(let window): .window(window.id, pid: window.pid, creationRank: window.creationRank)
        case .application(let app): .application(app.pid, started: app.process?.startDate ?? app.launchDate)
        }
    }

    var owner: SwitcherApplication {
        switch self {
        case .window(let window): SwitcherApplication(pid: window.pid, name: window.appName, bundleID: window.bundleID, isHidden: window.isHidden, process: window.process)
        case .application(let app): app
        }
    }

    var recency: Int { self.window?.mruRank ?? .max }
    var arrival: Int { self.window?.creationRank ?? .max }
    var space: UInt64 { self.window?.spaceID.rawValue ?? .max }
    var title: String { self.window?.title ?? "" }
    var isMinimized: Bool { self.window?.isMinimized ?? false }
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

        func accepts(_ origin: SwitcherEvent.Origin) -> Bool {
            switch origin {
            case .panel(let id): id == session
            case .keys(let held): held == hold
            }
        }
    }

    private struct Group: Equatable, Sendable {
        let key: GroupKey
        let representative: SwitcherCandidate
        let members: Set<SwitcherCandidate.Target>
        let count: Int

        func successor(in groups: [Self]) -> Int? {
            let target = representative.target
            let retained = groups.firstIndex { $0.members.contains(target) } ?? groups.firstIndex { $0.key == key }
            let scores = groups.indexed().lazy.map { index, group -> (index: Int, overlap: Int) in (index, group.members.count { member in members.contains(member) }) }
            let matches = scores.filter { $0.overlap > 0 }
            return retained ?? matches.max { current, candidate in current.overlap < candidate.overlap }?.index
        }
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
    private var hasNavigated: Bool

    init(_ profile: SwitcherProfile, query: String, input: Input, displayID: Display.ID?, in desktop: DesktopState, previous: Self? = nil, starting direction: SwitcherNavigation? = nil) {
        let (filter, space, display) = (profile.filter, desktop.activeSpaceID, desktop.activeDisplayID)
        let focused = desktop.focusedWindowID.flatMap { id in desktop.windows[id] }
        let app = desktop.frontmostPID ?? focused?.pid
        let bundle = (focused?.pid == app ? focused?.bundleID : nil) ?? desktop.applications.first { $0.pid == app }?.bundleID
        let windowless: [SwitcherCandidate] =
            switch filter.includeWindowlessApps {
            case true: desktop.applications.filter { [owners = Set(desktop.windows.values.lazy.map(\.pid))] app in !owners.contains(app.pid) }.map(SwitcherCandidate.application)
            case false: []
            }
        let admitted = chain(desktop.windows.values.lazy.map(SwitcherCandidate.window), windowless).filter { item in
            let owner = item.owner
            return !filter.excludedBundleIDs.contains(owner.bundleID)
                && filter.conditions.allSatisfy { (condition: SwitcherFilter.Condition) -> Bool in
                    switch condition {
                    case .activeApp:
                        switch bundle {
                        case let id? where !id.isEmpty: id == owner.bundleID
                        default: app == nil || app == owner.pid
                        }
                    case .activeSpace: space.map { active in active == item.window?.spaceID } ?? true
                    case .activeDisplay: display.map { active in active == item.window?.displayID } ?? true
                    case .notMinimized: !item.isMinimized
                    case .notHidden: !owner.isHidden
                    case .notFullscreen: item.window?.isFullscreen != true
                    }
                }
        }
        let primary: [KeyPathComparator<SwitcherCandidate>] =
            switch profile.order {
            case .recentlyUsed: []
            case .spaceOrder: [KeyPathComparator(\.space)]
            case .alphabetical: [KeyPathComparator(\.owner.name), KeyPathComparator(\.title)]
            case .creationOrder: [KeyPathComparator(\.arrival)]
            }
        let ordered = admitted.sorted(using: primary + [KeyPathComparator(\.recency), KeyPathComparator(\.window?.id), KeyPathComparator(\.owner.bundleID), KeyPathComparator(\.owner.pid)])
        let ranked = SearchMatcher(query).ranked(ordered) { item in
            let owner = item.owner
            return SearchableCandidate(title: item.title, keywords: [owner.name, owner.bundleID], subtitle: owner.name)
        }
        let key = { (item: SwitcherCandidate) -> GroupKey in
            let owner = item.owner
            return switch (filter.grouping, owner.bundleID, item.window?.tabGroupID) {
            case (.app, "", _): .process(owner.pid)
            case (.app, let bundleID, _): .app(bundleID: bundleID)
            case (.tab, let bundleID, let tab?): .tab(pid: owner.pid, bundleID: bundleID, id: tab)
            case (.tab, _, nil), (.window, _, _): .individual(item.target)
            }
        }
        let sizes = [GroupKey: Int](admitted.lazy.map { (key($0), 1) }, uniquingKeysWith: +)
        let pinned: SwitcherCandidate.Target? =
            switch previous {
            case let old? where old.hasNavigated || old.query == query: old.selectedCandidate?.target
            default: nil
            }
        let groups = OrderedDictionary(grouping: ranked, by: key).compactMap { group, members in
            let selected = pinned.flatMap { target in members.first { $0.target == target } } ?? members.first
            return selected.map { item in Group(key: group, representative: item, members: Set(members.lazy.map(\.target)), count: sizes[group, default: members.count]) }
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
        hasNavigated = previous?.hasNavigated ?? false
        let spaces = Dictionary(grouping: desktop.managedSurfaces, by: \.displayUUID).values.filter { spaces in spaces.count > 1 }
        desktops = Dictionary(spaces.flatMap { spaces in spaces.enumerated().map { offset, surface in (surface.spaceID, offset + 1) } }) { first, _ in first }
    }

    var id: UInt64 { input.session }
    var items: [SwitcherCandidate] { groups.map(\.representative) }
    var groupCounts: [SwitcherCandidate.ID: Int] { Dictionary(uniqueKeysWithValues: groups.lazy.map { group in (group.representative.id, group.count) }) }
    var selectedCandidate: SwitcherCandidate? { groups.dropFirst(selectedIndex).first?.representative }

    consuming func searching() -> Self {
        input = Input(session: id, focus: .search)
        return self
    }

    consuming func navigating(_ step: SwitcherNavigation) -> Self {
        selectedIndex = step.destination(from: selectedIndex, count: groups.count, columns: columns)
        hasNavigated = true
        return self
    }

    func desktop(of candidate: SwitcherCandidate) -> Desktop? { candidate.window.flatMap { window in window.isFullscreen ? .fullscreen : desktops[window.spaceID].map(Desktop.ordinal) } }

    func candidate(_ target: SwitcherCandidate.Target) -> SwitcherCandidate? { matches.first { candidate in candidate.target == target } }
}
