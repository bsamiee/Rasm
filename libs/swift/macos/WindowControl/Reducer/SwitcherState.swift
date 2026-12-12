internal import Algorithms
internal import Foundation
internal import Search
internal import Tagged
internal import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

private enum GroupKey: Hashable {
    case window(WindowSnapshot.ID)
    case tab(bundleID: String, id: String)
    case app(bundleID: String)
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

    public init(conditions: Set<Condition> = [], grouping: Grouping = .window, excludedBundleIDs: Set<String> = []) {
        (self.conditions, self.grouping, self.excludedBundleIDs) = (conditions, grouping, excludedBundleIDs)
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

struct SwitcherState: Equatable, Sendable {
    // --- [PROPERTIES]

    let profile: SwitcherProfile
    let query: String
    let items: [WindowSnapshot]
    let groupCounts: [WindowSnapshot.ID: Int]
    let selectedIndex: Int

    var selectedCandidate: WindowSnapshot? { items.dropFirst(selectedIndex).first }

    // --- [NAVIGATION]

    func navigating(_ step: SwitcherNavigation, columns: Int) -> Self {
        let count = max(1, items.count)
        let index =
            switch step {
            case .next, .right: (selectedIndex + 1) % count
            case .previous, .left: (selectedIndex + count - 1) % count
            case .down: min(count - 1, selectedIndex + columns)
            case .up: max(0, selectedIndex - columns)
            case .first: 0
            case .last: count - 1
            }
        return Self(profile: profile, query: query, items: items, groupCounts: groupCounts, selectedIndex: index)
    }
}

extension SwitcherState {
    init(_ profile: SwitcherProfile, query: String, selecting selection: WindowSnapshot.ID?, in desktop: DesktopState) {
        let (filter, app, space, display) = (profile.filter, desktop.focusedWindowID.flatMap { id in desktop.windows[id]?.bundleID }, desktop.activeSpaceID, desktop.activeDisplayID)
        let admitted = desktop.windows.values.filter { (window: WindowSnapshot) -> Bool in
            !filter.excludedBundleIDs.contains(window.bundleID)
                && filter.conditions.allSatisfy { (condition: SwitcherFilter.Condition) -> Bool in
                    switch condition {
                    case .activeApp: app.map { active in active == window.bundleID } ?? true
                    case .activeSpace: space.map { active in active == window.spaceID } ?? true
                    case .activeDisplay: display.map { active in active == window.displayID } ?? true
                    case .notMinimized: !window.isMinimized
                    case .notHidden: !window.isHidden
                    case .notFullscreen: !window.isFullscreen
                    }
                }
        }
        let primary: [KeyPathComparator<WindowSnapshot>] =
            switch profile.order {
            case .recentlyUsed: []
            case .spaceOrder: [KeyPathComparator(\.spaceID)]
            case .alphabetical: [KeyPathComparator(\.appName), KeyPathComparator(\.title)]
            case .creationOrder: [KeyPathComparator(\.creationRank)]
            }
        let ordered: [WindowSnapshot] = admitted.sorted(using: primary + [KeyPathComparator(\.mruRank), KeyPathComparator(\.id)])
        let ranked = SearchMatcher(query).ranked(ordered) { window in (title: window.title, keywords: [window.appName, window.bundleID], subtitle: window.appName) }
        let key = { (window: WindowSnapshot) -> GroupKey in
            switch (filter.grouping, window.tabGroupID) {
            case (.app, _): .app(bundleID: window.bundleID)
            case (.tab, let tab?): .tab(bundleID: window.bundleID, id: tab)
            case (.tab, nil), (.window, _): .window(window.id)
            }
        }
        let sizes = Dictionary(admitted.map { window in (key(window), 1) }, uniquingKeysWith: +)
        let groups = ranked.map { window in (key: key(window), window: window) }.uniqued(on: \.key)
        let target = selection.flatMap { id in desktop.windows[id] }.map(key)
        self.init(
            profile: profile, query: query, items: groups.map(\.window), groupCounts: Dictionary(uniqueKeysWithValues: groups.map { group in (group.window.id, sizes[group.key, default: 1]) }),
            selectedIndex: groups.firstIndex { group in group.key == target } ?? 0)
    }
}
