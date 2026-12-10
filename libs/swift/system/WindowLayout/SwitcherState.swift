internal import Foundation
internal import Search

// --- [TYPES] ---------------------------------------------------------------------------

public enum SwitcherOrder: String, Hashable, Codable, Sendable, CaseIterable {
    case recentlyUsed
    case spaceOrder
    case alphabetical
    case creationOrder
}

public enum SwitcherInlineAction: String, Hashable, Codable, Sendable, CaseIterable {
    case close
    case toggleMinimize
    case toggleFullscreen
    case hideApp
    case quitApp
}

public enum SwitcherNavigation: String, Hashable, Codable, Sendable, CaseIterable {
    case next
    case previous
    case up
    case down
    case left
    case right
    case first
    case last
}

private enum TabGroupKey<WindowID: Hashable>: Hashable {
    case window(WindowID)
    case tab(bundleID: String, id: String)
    case app(bundleID: String)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SwitcherFilter: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let activeAppOnly: Bool
    public let activeSpaceOnly: Bool
    public let activeDisplayOnly: Bool
    public let includeMinimized: Bool
    public let includeHidden: Bool
    public let includeFullscreen: Bool
    public let includeWindowlessApps: Bool
    public let groupByApp: Bool
    public let groupTabs: Bool
    public let excludedBundleIDs: Set<String>

    // --- [CONSTANTS]

    public static let allWindows = Self()

    // --- [INITIALIZATION]

    public init(
        activeAppOnly: Bool = false,
        activeSpaceOnly: Bool = false,
        activeDisplayOnly: Bool = false,
        includeMinimized: Bool = true,
        includeHidden: Bool = true,
        includeFullscreen: Bool = true,
        includeWindowlessApps: Bool = false,
        groupByApp: Bool = false,
        groupTabs: Bool = false,
        excludedBundleIDs: Set<String> = [],
    ) {
        self.activeAppOnly = activeAppOnly
        self.activeSpaceOnly = activeSpaceOnly
        self.activeDisplayOnly = activeDisplayOnly
        self.includeMinimized = includeMinimized
        self.includeHidden = includeHidden
        self.includeFullscreen = includeFullscreen
        self.includeWindowlessApps = includeWindowlessApps
        self.groupByApp = groupByApp
        self.groupTabs = groupTabs
        self.excludedBundleIDs = excludedBundleIDs
    }
}

public struct SwitcherProfile: Hashable, Codable, Sendable {
    public let slot: Int
    public let title: String
    public let filter: SwitcherFilter
    public let order: SwitcherOrder

    public init(slot: Int, title: String, filter: SwitcherFilter = .allWindows, order: SwitcherOrder = .recentlyUsed) {
        self.slot = min(max(1, slot), 9)
        self.title = title
        self.filter = filter
        self.order = order
    }
}

public struct SwitcherCandidate<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let id: WindowID
    public let appBundleID: String
    public let appName: String
    public let title: String
    public let tabGroupID: String?
    public let spaceID: SpaceID
    public let displayID: DisplayID
    public let mruRank: Int
    public let creationRank: Int
    public let isMinimized: Bool
    public let isHidden: Bool
    public let isFullscreen: Bool
    public let isWindowless: Bool

    public init(
        id: WindowID,
        appBundleID: String,
        appName: String,
        title: String,
        tabGroupID: String? = nil,
        spaceID: SpaceID = 0,
        displayID: DisplayID = 0,
        mruRank: Int = 0,
        creationRank: Int = 0,
        isMinimized: Bool = false,
        isHidden: Bool = false,
        isFullscreen: Bool = false,
        isWindowless: Bool = false,
    ) {
        self.id = id
        self.appBundleID = appBundleID
        self.appName = appName
        self.title = title
        self.tabGroupID = tabGroupID
        self.spaceID = spaceID
        self.displayID = displayID
        self.mruRank = mruRank
        self.creationRank = creationRank
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.isFullscreen = isFullscreen
        self.isWindowless = isWindowless
    }
}

extension SwitcherCandidate: Codable where WindowID: Codable {}

public struct SwitcherState<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public let profile: SwitcherProfile
    public let query: String
    public let items: [SwitcherCandidate<WindowID>]
    public let selectedIndex: Int
    public let groupCounts: [WindowID: Int]

    // --- [QUERIES]

    public var selectedCandidate: SwitcherCandidate<WindowID>? {
        items.indices.contains(selectedIndex) ? items[selectedIndex] : nil
    }

    // --- [OPERATIONS]

    public static func resolve(
        profile: SwitcherProfile,
        candidates: [SwitcherCandidate<WindowID>],
        activeAppBundleID: String? = nil,
        activeSpaceID: SpaceID? = nil,
        activeDisplayID: DisplayID? = nil,
        query: String = "",
        selectedID: WindowID? = nil,
    ) -> Self {
        let rule: Rule<SwitcherCandidate<WindowID>> = profile.filter.rule(
            activeAppBundleID: activeAppBundleID,
            activeSpaceID: activeSpaceID,
            activeDisplayID: activeDisplayID,
        )
        let filtered = candidates.filter(rule.test)

        let ordered: [SwitcherCandidate<WindowID>] =
            switch profile.order {
                case .recentlyUsed:
                    filtered.sorted { lhs, rhs in lhs.mruRank < rhs.mruRank }
                case .spaceOrder:
                    filtered.sorted { lhs, rhs in (lhs.spaceID, lhs.mruRank) < (rhs.spaceID, rhs.mruRank) }
                case .alphabetical:
                    filtered.sorted { lhs, rhs in
                        let appOrder = lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
                        return appOrder == .orderedSame ? lhs.title < rhs.title : appOrder == .orderedAscending
                    }
                case .creationOrder:
                    filtered.sorted { lhs, rhs in lhs.creationRank < rhs.creationRank }
            }

        let matcher = SearchMatcher(query)
        let ranked =
            matcher.isEmpty
            ? ordered
            : matcher.ranked(ordered) { item in (title: item.title, keywords: [item.appName, item.appBundleID], subtitle: item.appName) }

        let key: (SwitcherCandidate<WindowID>) -> TabGroupKey<WindowID> = { profile.filter.groupKey(for: $0) }
        let groupSizes = Dictionary(grouping: filtered, by: key).mapValues(\.count)
        let grouped = ranked.uniqued(by: key)
        let counts = Dictionary(grouped.map { item in (item.id, groupSizes[key(item)] ?? 1) }, uniquingKeysWith: max)
        let selectedGroup = selectedID.flatMap { target in filtered.first { item in item.id == target }.map(key) }
        let nextIndex = selectedGroup.flatMap { target in grouped.firstIndex { item in key(item) == target } } ?? 0
        return Self(profile: profile, query: query, items: grouped, selectedIndex: nextIndex, groupCounts: counts)
    }

    public func navigating(_ step: SwitcherNavigation, columns: Int = 1) -> Self {
        guard !items.isEmpty else { return self }
        let count = items.count
        let cols = min(count, max(1, columns))
        let nextIndex: Int =
            switch step {
                case .next, .right: (selectedIndex + 1) % count
                case .previous, .left: (selectedIndex - 1 + count) % count
                case .down: min(count - 1, selectedIndex + cols)
                case .up: max(0, selectedIndex - cols)
                case .first: 0
                case .last: count - 1
            }
        return Self(profile: profile, query: query, items: items, selectedIndex: nextIndex, groupCounts: groupCounts)
    }
}

extension SwitcherFilter {
    fileprivate func rule<WindowID: Hashable & Sendable>(
        activeAppBundleID: String?,
        activeSpaceID: SpaceID?,
        activeDisplayID: DisplayID?,
    ) -> Rule<SwitcherCandidate<WindowID>> {
        let appConstraint = activeAppOnly ? activeAppBundleID : nil
        let spaceConstraint = activeSpaceOnly ? activeSpaceID : nil
        let displayConstraint = activeDisplayOnly ? activeDisplayID : nil
        let rules: [Rule<SwitcherCandidate<WindowID>>] = [
            Rule { item in !excludedBundleIDs.contains(item.appBundleID) },
            Rule { item in appConstraint.map { $0 == item.appBundleID } ?? true },
            Rule { item in spaceConstraint.map { $0 == item.spaceID } ?? true },
            Rule { item in displayConstraint.map { $0 == item.displayID } ?? true },
            Rule { item in includeMinimized || !item.isMinimized },
            Rule { item in includeHidden || !item.isHidden },
            Rule { item in includeFullscreen || !item.isFullscreen },
            Rule { item in includeWindowlessApps || !item.isWindowless },
        ]
        return rules.reduce(Rule { _ in true }, &&)
    }

    fileprivate func groupKey<WindowID: Hashable & Sendable>(for item: SwitcherCandidate<WindowID>) -> TabGroupKey<WindowID> {
        switch (groupByApp, groupTabs, item.tabGroupID) {
            case (true, _, _): .app(bundleID: item.appBundleID)
            case (false, true, let tab?): .tab(bundleID: item.appBundleID, id: tab)
            case (false, true, nil), (false, false, _): .window(item.id)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct Rule<Subject>: Sendable {
    let test: @Sendable (Subject) -> Bool

    static func && (lhs: Self, rhs: Self) -> Self {
        Self { lhs.test($0) && rhs.test($0) }
    }
}
