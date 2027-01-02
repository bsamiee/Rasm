internal import Algorithms
internal import Applications
internal import CasePaths
public import Desktop
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Search
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct SwitcherFilter: Hashable, Sendable {
    public enum Condition: String, Codable, Sendable, CaseIterable {
        case activeApp
        case activeSpace
        case activeDisplay
        case minimized
        case notMinimized
        case hidden
        case notHidden
        case fullscreen
        case notFullscreen
    }

    public enum Grouping: String, Codable, Sendable, CaseIterable {
        case window
        case tab
        case app
    }

    public var conditions: Set<Condition> = []
    public var grouping: Grouping = .window
    public var includedBundleIDs: Set<String>? = nil
    public var excludedBundleIDs: Set<String> = []
    public var displayIDs: Set<UUID>? = nil
    public var spaceIDs: Set<Tagged<Space, UInt64>>? = nil
    public var includeWindowlessApps: Bool = false

    fileprivate func candidates(in desktop: DesktopState) -> [SwitcherCandidate] {
        let (space, display) = (desktop.activeSpaceID, desktop.activeDisplayID)
        let (app, bundleID) = desktop.activeApplication
        let displays = displayIDs.map { ids in Set(desktop.displays.lazy.filter { display in ids.contains(display.uuid) }.map(\.id)) }
        let windowless = includeWindowlessApps ? desktop.windowlessApplications : []
        return chain(desktop.windows.values.lazy.map(SwitcherCandidate.window), windowless).filter { item in
            let (owner, window) = (item.owner, item.window)
            return !excludedBundleIDs.contains(owner.bundleID) && includedBundleIDs?.contains(owner.bundleID) != false
                && displays.map { ids in window.map { ids.contains($0.displayID) } == true } != false && spaceIDs.map { ids in window.map { ids.contains($0.spaceID) } == true } != false
                && conditions.allSatisfy { (condition: Condition) -> Bool in
                    switch condition {
                    case .activeApp: bundleID?.isEmpty == false ? bundleID == owner.bundleID : app == nil || app == owner.pid
                    case .activeSpace: space == nil || space == window?.spaceID
                    case .activeDisplay: display == nil || display == window?.displayID
                    case .minimized: item.isMinimized
                    case .notMinimized: !item.isMinimized
                    case .hidden: owner.isHidden
                    case .notHidden: !owner.isHidden
                    case .fullscreen: window?.isFullscreen == true
                    case .notFullscreen: window?.isFullscreen != true
                    }
                }
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct SwitcherProfile: Hashable, Sendable {
    public enum Order: String, Codable, Sendable, CaseIterable {
        case recentlyUsed
        case spaceOrder
        case alphabetical
        case creationOrder

        fileprivate func comparators(_ direction: SortOrder) -> [KeyPathComparator<SwitcherCandidate>] {
            let primary: [KeyPathComparator<SwitcherCandidate>] =
                switch self {
                case .recentlyUsed: [KeyPathComparator(\.recency, order: direction)]
                case .spaceOrder: [KeyPathComparator(\.space, order: direction)]
                case .alphabetical: [KeyPathComparator(\.owner.name, order: direction), KeyPathComparator(\.title, order: direction)]
                case .creationOrder: [KeyPathComparator(\.arrival, order: direction)]
                }
            return primary + [KeyPathComparator(\.recency), KeyPathComparator(\.window?.id), KeyPathComparator(\.owner.bundleID), KeyPathComparator(\.owner.pid)]
        }
    }

    public var slot: Int = 1
    public var title: String = ""
    public var filter: SwitcherFilter = SwitcherFilter()
    public var order: Order = .recentlyUsed
    public var direction: SortOrder = .forward
}

struct SwitcherApplication: Equatable, Sendable {
    let pid: pid_t
    let name: String
    let bundleID: String
    let isHidden: Bool
    var launchDate: Date?
    var running: RunningApplication?
    var windowOwner: ProcessInstance?

    var process: ProcessInstance? { running?.process ?? windowOwner }
}

@CasePathable @dynamicMemberLookup enum SwitcherCandidate: Equatable, Sendable {
    enum Target: Hashable, Sendable {
        case window(WindowSnapshot.ID, instance: UUID?, pid: pid_t, creationRank: Int)
        case application(RunningApplication)
        case listing(pid_t, started: Date?)
    }

    case window(WindowSnapshot)
    case application(SwitcherApplication)

    var target: Target {
        switch self {
        case .window(let window): .window(window.id, instance: window.instance, pid: window.pid, creationRank: window.creationRank)
        case .application(let app): app.running.map(Target.application) ?? .listing(app.pid, started: app.launchDate)
        }
    }

    var owner: SwitcherApplication {
        switch self {
        case .window(let window): SwitcherApplication(pid: window.pid, name: window.appName, bundleID: window.bundleID, isHidden: window.isHidden, windowOwner: window.process)
        case .application(let app): app
        }
    }

    var recency: Int { self.window?.mruRank ?? .max }
    var arrival: Int { self.window?.creationRank ?? .max }
    var space: UInt64 { self.window?.spaceID.rawValue ?? .max }
    var title: String { self.window?.title ?? "" }
    var isMinimized: Bool { self.window?.isMinimized ?? false }

    var windowActions: [SystemWindowCommand] {
        switch self {
        case .window(let window): SystemWindowCommand.allCases.filter { command in command != (window.isMinimized ? .minimize : .unminimize) }
        case .application(let app): app.running == nil ? [] : [.hide, .quit]
        }
    }
}

struct SwitcherState: Equatable, Sendable {
    enum Desktop: Equatable, Sendable {
        case ordinal(Int)
        case fullscreen
    }

    struct Input: Equatable, Sendable {
        let session: UInt64
        var hold: SwitcherHold?

        func accepts(_ origin: SwitcherEvent.Origin) -> Bool {
            switch origin {
            case .panel(let id): id == session
            case .keys(let held): held == hold
            }
        }
    }

    struct Group: Equatable, Sendable {
        fileprivate let key: GroupKey
        let representative: SwitcherCandidate
        let members: Set<SwitcherCandidate.Target>
        let count: Int
    }

    private struct Candidates: Equatable, Sendable {
        let ordered: [SwitcherCandidate]
        let groupCounts: [GroupKey: Int]
        let index: SearchIndex<SwitcherCandidate>

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.ordered == rhs.ordered && lhs.groupCounts == rhs.groupCounts }
    }

    private(set) var input: Input
    let displayID: Display.ID?
    let profile: SwitcherProfile
    private let candidates: Candidates
    private(set) var query: String
    private(set) var queryOrdinal: UInt64
    private(set) var groups: [Group] = []
    private var matches: [SwitcherCandidate.Target: SwitcherCandidate] = [:]
    private let desktops: [Tagged<Space, UInt64>: Int]
    var columns: Int
    private(set) var selectedIndex = 0
    private var hasNavigated: Bool

    init(
        _ profile: SwitcherProfile, query: String, ordinal: UInt64 = 0, input: Input, displayID: Display.ID?, in desktop: DesktopState, previous: Self? = nil,
        starting direction: SwitcherNavigation? = nil
    ) {
        let ordered = profile.filter.candidates(in: desktop).sorted(using: profile.order.comparators(profile.direction))
        let groupCounts = [GroupKey: Int](ordered.lazy.map { (GroupKey($0, by: profile.filter.grouping), 1) }, uniquingKeysWith: +)
        let index = SearchIndex(ordered) { item in
            let owner = item.owner
            return SearchableCandidate(title: item.title, keywords: [owner.name, owner.bundleID], subtitle: owner.name)
        }
        candidates = Candidates(ordered: ordered, groupCounts: groupCounts, index: index)
        (self.input, self.displayID, self.profile, self.query, queryOrdinal) = (input, displayID, profile, query, max(ordinal, previous?.queryOrdinal ?? 0))
        columns = previous?.columns ?? desktop.policy.switcherColumns
        hasNavigated = previous?.hasNavigated ?? false
        let spaces = Dictionary(grouping: desktop.managedSurfaces, by: \.displayUUID).values.filter { spaces in spaces.count > 1 }
        desktops = Dictionary(spaces.flatMap { spaces in spaces.enumerated().map { offset, surface in (surface.spaceID, offset + 1) } }) { first, _ in first }
        let windowless = profile.filter.includeWindowlessApps ? desktop.windowlessApplications : []
        let target = desktop.focusedWindow.map(SwitcherCandidate.window)?.target ?? windowless.first { item in item.owner.pid == desktop.activeApplication.pid }?.target
        rank(previous: previous, focused: target, starting: direction)
    }

    private mutating func rank(previous: Self?, focused: SwitcherCandidate.Target? = nil, starting direction: SwitcherNavigation? = nil) {
        let ranked = query.isEmpty ? candidates.ordered : candidates.index.ranked(query)
        let matching = Dictionary(ranked.lazy.map { ($0.target, $0) }) { first, _ in first }
        matches = matching
        let pinned = previous.flatMap { old in old.hasNavigated || old.query == query ? old.selectedCandidate?.target : nil }
        let grouped = OrderedDictionary(grouping: ranked) { GroupKey($0, by: profile.filter.grouping) }
        groups = grouped.compactMap { group, members in
            let targets = Set(members.lazy.map(\.target))
            let selected = pinned.flatMap { targets.contains($0) ? matching[$0] : nil } ?? members.first
            return selected.map { Group(key: group, representative: $0, members: targets, count: candidates.groupCounts[group, default: members.count]) }
        }
        let selected =
            previous.map { old -> Int? in
                let byTarget = Dictionary(groups.indexed().lazy.flatMap { index, group in group.members.lazy.map { ($0, index) } }) { first, _ in first }
                func successor(_ group: Group) -> Int? {
                    byTarget[group.representative.target] ?? grouped.index(forKey: group.key)
                        ?? [Int: Int](group.members.lazy.compactMap { byTarget[$0] }.map { ($0, 1) }, uniquingKeysWith: +).max { lhs, rhs in (lhs.value, rhs.key) < (rhs.value, lhs.key) }?.key
                }
                return groups.isEmpty
                    ? nil
                    : old.groups.indices.firstNonNil { distance in
                        let (next, prior) = (old.selectedIndex + distance, old.selectedIndex - distance)
                        return (next < old.groups.count ? successor(old.groups[next]) : nil) ?? (distance > 0 && prior >= 0 ? successor(old.groups[prior]) : nil)
                    }
            } ?? focused.flatMap { target in groups.firstIndex { group in group.members.contains(target) } }
        let first = direction == .previous ? max(0, groups.count - 1) : 0
        selectedIndex = selected.map { index in direction?.destination(from: index, count: groups.count, columns: columns) ?? index } ?? first
    }

    fileprivate func searching(_ text: String, ordinal: UInt64) -> Self {
        var next = searching()
        (next.queryOrdinal, next.query) = (ordinal, text)
        next.rank(previous: self)
        return next
    }

    var id: UInt64 { input.session }
    var selectedCandidate: SwitcherCandidate? { groups.dropFirst(selectedIndex).first?.representative }

    consuming func searching() -> Self {
        input.hold = nil
        return self
    }

    consuming func navigating(_ step: SwitcherNavigation) -> Self {
        selectedIndex = step.destination(from: selectedIndex, count: groups.count, columns: columns)
        hasNavigated = true
        return self
    }

    func desktop(of candidate: SwitcherCandidate) -> Desktop? { candidate.window.flatMap { window in window.isFullscreen ? .fullscreen : desktops[window.spaceID].map(Desktop.ordinal) } }
    func candidate(_ target: SwitcherCandidate.Target) -> SwitcherCandidate? { matches[target] }

    fileprivate func showing(_ profile: SwitcherProfile, in desktop: DesktopState) -> Self {
        profile == self.profile ? self : Self(profile, query: query, input: input, displayID: displayID, in: desktop, previous: self)
    }
}

private enum GroupKey: Hashable, Sendable {
    case individual(SwitcherCandidate.Target)
    case tab(NativeTabGroup, bundleID: String)
    case app(bundleID: String)
    case process(pid_t, ProcessInstance?)

    init(_ item: SwitcherCandidate, by grouping: SwitcherFilter.Grouping) {
        let owner = item.owner
        self =
            switch grouping {
            case .app: owner.bundleID.isEmpty ? .process(owner.pid, owner.process) : .app(bundleID: owner.bundleID)
            case .tab: item.window?.nativeTabGroup.map { .tab($0, bundleID: owner.bundleID) } ?? .individual(item.target)
            case .window: .individual(item.target)
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    fileprivate var activeApplication: (pid: pid_t?, bundleID: String?) {
        let pid = frontmostPID ?? (focusFailure == nil ? focusedWindow?.pid : nil)
        return (pid, focusedWindow.flatMap { window in window.pid == pid ? window.bundleID : nil } ?? applications.first { application in application.pid == pid }?.bundleID)
    }

    fileprivate var windowlessApplications: [SwitcherCandidate] {
        let owners = Set(windows.values.lazy.compactMap(\.process))
        let unresolved = Set(windows.values.lazy.filter { $0.process == nil }.map(\.pid))
        return applications.compactMap { app in !unresolved.contains(app.pid) && app.process.map(owners.contains) != true ? .application(app) : nil }
    }

    // --- [SESSION]

    mutating func openSwitcher(slot: Int, starting: (hold: SwitcherHold, direction: SwitcherNavigation)? = nil) -> [DesktopEffect] {
        switcherProfile(slot).map { profile in
            pendingActivation = nil
            let current = interactionMode[case: \.switcher]
            let previous = starting == nil ? current : nil
            let teardown = current == nil ? exitInteractionMode() : []
            switcherGeneration &+= previous == nil ? 1 : 0
            let input = SwitcherState.Input(session: previous?.id ?? switcherGeneration, hold: starting?.hold)
            let panel = SwitcherState(
                profile, query: previous?.query ?? "", input: input, displayID: previous?.displayID ?? activeDisplayID, in: self, previous: previous, starting: starting?.direction)
            return teardown + show(.switcher(panel))
        } ?? []
    }

    var refreshedSwitcher: InteractionMode {
        interactionMode[case: \.switcher].map { current in
            switcherProfile(current.profile.slot).map { profile in
                .switcher(SwitcherState(profile, query: current.query, input: current.input, displayID: current.displayID, in: self, previous: current))
            } ?? .idle
        } ?? interactionMode
    }

    mutating func stepSwitcher(_ direction: SwitcherNavigation) -> [DesktopEffect] { interactionMode[case: \.switcher].map { show(.switcher($0.navigating(direction))) } ?? openSwitcher(slot: 1) }

    private func switcherProfile(_ slot: Int) -> SwitcherProfile? { policy.switcherProfiles.first { profile in profile.slot == slot } ?? policy.switcherProfiles.first }

    // --- [INPUT]

    mutating func steerSwitcher(_ event: SwitcherEvent) -> [DesktopEffect] {
        let current = interactionMode[case: \.switcher]
        return switch event {
        case .began(let hold, let direction):
            bindings.switcherMatch(for: hold.shortcut, reversing: hold.reversing).opening.flatMap { link, slot in link == hold.link ? openSwitcher(slot: slot, starting: (hold, direction)) : nil }
                ?? []
        case .acted(let action, let origin): current.flatMap { state in state.input.accepts(origin) ? act(action, in: state) : nil } ?? []
        }
    }

    private mutating func act(_ action: SwitcherEvent.Action, in state: SwitcherState) -> [DesktopEffect] {
        switch action {
        case .columns(let columns):
            var next = state
            next.columns = max(1, columns)
            return show(.switcher(next))
        case .query(_, let ordinal) where ordinal <= state.queryOrdinal: return []
        case .query(let text, let ordinal): return show(.switcher(state.searching(text, ordinal: ordinal)))
        case .profile(let slot): return show(.switcher(state.showing(switcherProfile(slot) ?? state.profile, in: self)))
        case .cycle(let slot, let direction): return show(.switcher(state.showing(switcherProfile(slot) ?? state.profile, in: self).navigating(direction)))
        case .search: return show(.switcher(state.searching()))
        case .navigate(let direction): return show(.switcher(state.navigating(direction)))
        case .commit: return activateSwitcher(state.selectedCandidate)
        case .activate(let target): return state.candidate(target).map { candidate in activateSwitcher(candidate) } ?? []
        case .perform(let command, let target): return performSwitcherAction(command, on: target.map(state.candidate) ?? state.selectedCandidate)
        case .cancel: return exitInteractionMode()
        }
    }

    // --- [ACTIONS]

    mutating func performSwitcherAction(_ command: SystemWindowCommand) -> [DesktopEffect] { performSwitcherAction(command, on: interactionMode[case: \.switcher]?.selectedCandidate) }

    private mutating func performSwitcherAction(_ command: SystemWindowCommand, on candidate: SwitcherCandidate?) -> [DesktopEffect] {
        switch candidate.flatMap({ candidate in candidate.windowActions.contains(command) ? candidate : nil }) {
        case .window(let window)?: execute(.system(command), on: current(window))
        case .application(let app)?: app.running.map { application in [command == .quit ? .quitApplication(application) : .hideApplication(application)] } ?? []
        case nil: []
        }
    }

    private mutating func activateSwitcher(_ candidate: SwitcherCandidate?) -> [DesktopEffect] {
        interactionMode = .idle
        return switch candidate {
        case .window(let selected): current(selected).map { window in reveal(window, in: workspaceKey(for: window)) } ?? []
        case .application(let app): app.running.map { application in [.activateApplication(application)] } ?? []
        case nil: []
        }
    }

    private mutating func reveal(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?) -> [DesktopEffect] {
        let distant = key.flatMap { key in !window.isSticky && key.surface.spaceID != 0 && activeSpaceByDisplay[key.surface.displayUUID].map { $0 != key.surface.spaceID } == true ? key : nil }
        return distant.map { key in requestSpace(for: key, selecting: window) } ?? revealSwitcherWindow(window, in: key)
    }

    mutating func completeWorkspaceActivation() -> (surface: ZoneSurfaceKey?, effects: [DesktopEffect]) {
        let awaited = pendingActivation.flatMap { activation -> WorkspaceActivation? in
            let current = activeSpaceByDisplay[activation.display.uuid]
            let valid = current == activation.origin || current == activation.destination.surface.spaceID
            return valid && accepts(activation.destination) && display(uuid: activation.display.uuid) == activation.display ? activation : nil
        }
        let arrived = awaited.flatMap { activation in activeSpaceByDisplay[activation.destination.surface.displayUUID] == activation.destination.surface.spaceID ? activation : nil }
        pendingActivation = arrived == nil ? awaited : nil
        switch (arrived?.destination, arrived?.window) {
        case (let key?, nil): return (workspaceKey(on: key.surface) == key ? nil : key.surface, activateWorkspace(key))
        case (let key?, let selected?):
            let window = current(selected).flatMap { window in workspaceKey(for: window) == key ? window : nil }
            return window.map { window in (isScratchpad(window.id) || edgeHidden[id: window.id] != nil ? nil : key.surface, revealSwitcherWindow(window, in: key)) } ?? (nil, [])
        case (nil, _): return (nil, [])
        }
    }

    private mutating func revealSwitcherWindow(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?) -> [DesktopEffect] {
        windows[window.id]?.isHidden = false
        windows[window.id]?.isMinimized = false
        let isSeparate = isScratchpad(window.id) || edgeHidden[id: window.id] != nil
        let dedicated = key.flatMap { key in !isSeparate && isWorkspaceVisible(workspaceKey(on: key.surface)) ? key : nil }
        switch dedicated {
        case let destination?:
            let tabs = zoneTabs.filter { slot, group in slot.surface == destination.surface && group.members.contains(window.id) }
            tabs.forEach { slot, group in zoneTabs[slot] = group.focusing(window.id) }
            return activateWorkspace(destination, selecting: window.id)
        case nil:
            let revealed = revealAtEdge([(window.id, .revealed)])
            let restored = restoring(window, to: key?.surface.spaceID ?? activeSpaceID)
            return revealed + restored + focus(window.id)
        }
    }
}
