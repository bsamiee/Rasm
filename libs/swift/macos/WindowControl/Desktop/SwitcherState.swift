internal import Algorithms
internal import Applications
internal import CasePaths
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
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
        case .window(let window): [.close, window.isMinimized ? .unminimize : .minimize, .minimizeOthers, .fullscreen, .hide, .quit]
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

    private(set) var input: Input
    let displayID: Display.ID?
    let profile: SwitcherProfile
    let query: String
    let queryOrdinal: UInt64
    let groups: [Group]
    private let matches: [SwitcherCandidate]
    private let desktops: [Tagged<Space, UInt64>: Int]
    var columns: Int
    private(set) var selectedIndex: Int
    private var hasNavigated: Bool

    init(
        _ profile: SwitcherProfile, query: String, ordinal: UInt64 = 0, input: Input, displayID: Display.ID?, in desktop: DesktopState, previous: Self? = nil,
        starting direction: SwitcherNavigation? = nil
    ) {
        let (filter, space, display) = (profile.filter, desktop.activeSpaceID, desktop.activeDisplayID)
        let focused = desktop.focusedWindow
        let app = desktop.frontmostPID ?? (desktop.focusFailure == nil ? focused?.pid : nil)
        let bundle = (focused?.pid == app ? focused?.bundleID : nil) ?? desktop.applications.first { $0.pid == app }?.bundleID
        let owners = Set(desktop.windows.values.map(\.process))
        let unresolved = Set(desktop.windows.values.filter { window in window.process == nil }.map(\.pid))
        let windowless = (filter.includeWindowlessApps ? desktop.applications : []).filter { app in !unresolved.contains(app.pid) && (app.process == nil || !owners.contains(app.process)) }.map(
            SwitcherCandidate.application)
        let admitted = chain(desktop.windows.values.lazy.map(SwitcherCandidate.window), windowless).filter { item in
            let owner = item.owner
            return !filter.excludedBundleIDs.contains(owner.bundleID)
                && filter.conditions.allSatisfy { (condition: SwitcherFilter.Condition) -> Bool in
                    switch condition {
                    case .activeApp: bundle?.isEmpty == false ? bundle == owner.bundleID : app == nil || app == owner.pid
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
            case (.app, "", _): .process(owner.pid, owner.process)
            case (.app, let bundleID, _): .app(bundleID: bundleID)
            case (.tab, let bundleID, let tab?): .tab(pid: owner.pid, process: owner.process, bundleID: bundleID, id: tab)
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
        let byTarget = Dictionary(groups.indexed().flatMap { index, group in group.members.map { member in (member, index) } }) { first, _ in first }
        let byKey = Dictionary(groups.indexed().map { index, group in (group.key, index) }) { first, _ in first }
        let successor = { (group: Group) -> Int? in
            let overlaps = [Int: Int](group.members.compactMap { member in byTarget[member] }.map { index in (index, 1) }, uniquingKeysWith: +)
            return byTarget[group.representative.target] ?? byKey[group.key] ?? overlaps.max { lhs, rhs in (lhs.value, rhs.key) < (rhs.value, lhs.key) }?.key
        }
        let selected: Int? =
            switch previous {
            case _ where groups.isEmpty: nil
            case let old?:
                old.groups.indices.firstNonNil { distance in
                    let index = old.selectedIndex
                    let neighbors = distance == 0 ? [index] : [index + distance, index - distance]
                    return neighbors.firstNonNil { offset in old.groups.indices.contains(offset) ? successor(old.groups[offset]) : nil }
                }
            case nil: (focused.map(SwitcherCandidate.window) ?? windowless.first { $0.owner.pid == app }).flatMap { item in groups.firstIndex { group in group.members.contains(item.target) } }
            }
        let first = direction == .previous ? max(0, groups.count - 1) : 0
        (self.input, self.displayID, self.profile, self.query, queryOrdinal, self.groups, matches) = (input, displayID, profile, query, max(ordinal, previous?.queryOrdinal ?? 0), groups, ranked)
        let columns = previous?.columns ?? desktop.policy.switcherColumns
        self.columns = columns
        selectedIndex = selected.map { index in direction?.destination(from: index, count: groups.count, columns: columns) ?? index } ?? first
        hasNavigated = previous?.hasNavigated ?? false
        let spaces = Dictionary(grouping: desktop.managedSurfaces, by: \.displayUUID).values.filter { spaces in spaces.count > 1 }
        desktops = Dictionary(spaces.flatMap { spaces in spaces.enumerated().map { offset, surface in (surface.spaceID, offset + 1) } }) { first, _ in first }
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
    func candidate(_ target: SwitcherCandidate.Target) -> SwitcherCandidate? { matches.first { candidate in candidate.target == target } }
}

extension SwitcherState {
    fileprivate func showing(_ profile: SwitcherProfile, in desktop: DesktopState) -> Self {
        profile == self.profile ? self : Self(profile, query: query, input: input, displayID: displayID, in: desktop, previous: self)
    }
}

private enum GroupKey: Hashable, Sendable {
    case individual(SwitcherCandidate.Target)
    case tab(pid: pid_t, process: ProcessInstance?, bundleID: String, id: String)
    case app(bundleID: String)
    case process(pid_t, ProcessInstance?)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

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
            return teardown + show(panel)
        } ?? []
    }

    var refreshedSwitcher: InteractionMode {
        interactionMode[case: \.switcher].map { current in
            switcherProfile(current.profile.slot).map { profile in
                .switcher(SwitcherState(profile, query: current.query, input: current.input, displayID: current.displayID, in: self, previous: current))
            } ?? .idle
        } ?? interactionMode
    }

    mutating func stepSwitcher(_ direction: SwitcherNavigation) -> [DesktopEffect] { interactionMode[case: \.switcher].map { current in show(current.navigating(direction)) } ?? openSwitcher(slot: 1) }

    mutating func cancelSwitcher() -> [DesktopEffect] {
        interactionMode = interactionMode.is(\.switcher) ? .idle : interactionMode
        return []
    }

    private func switcherProfile(_ slot: Int) -> SwitcherProfile? { policy.switcherProfiles.first { profile in profile.slot == slot } ?? policy.switcherProfiles.first }

    private mutating func show(_ next: SwitcherState) -> [DesktopEffect] {
        interactionMode = .switcher(next)
        return []
    }

    // --- [INPUT]

    mutating func steerSwitcher(_ event: SwitcherEvent) -> [DesktopEffect] {
        let current = interactionMode[case: \.switcher]
        return switch event {
        case .began(let hold, let direction):
            bindings.switcherMatch(for: hold.shortcut).opening.flatMap { link, slot in link == hold.link ? openSwitcher(slot: slot, starting: (hold, direction)) : nil } ?? []
        case .acted(let action, let origin): current.flatMap { state in state.input.accepts(origin) ? act(action, in: state) : nil } ?? []
        }
    }

    private mutating func act(_ action: SwitcherEvent.Action, in state: SwitcherState) -> [DesktopEffect] {
        switch action {
        case .columns(let columns):
            var next = state
            next.columns = max(1, columns)
            return show(next)
        case .query(_, let ordinal) where ordinal <= state.queryOrdinal: return []
        case .query(let text, let ordinal):
            return show(SwitcherState(state.profile, query: text, ordinal: ordinal, input: state.input, displayID: state.displayID, in: self, previous: state).searching())
        case .profile(let slot): return show(state.showing(switcherProfile(slot) ?? state.profile, in: self))
        case .cycle(let slot, let direction): return show(state.showing(switcherProfile(slot) ?? state.profile, in: self).navigating(direction))
        case .search: return show(state.searching())
        case .navigate(let direction): return show(state.navigating(direction))
        case .commit: return activateSwitcher(state.selectedCandidate)
        case .activate(let target): return state.candidate(target).map { candidate in activateSwitcher(candidate) } ?? []
        case .perform(let command, let target): return performSwitcherAction(command, on: target.map(state.candidate) ?? state.selectedCandidate)
        case .cancel: return cancelSwitcher()
        }
    }

    // --- [ACTIONS]

    mutating func performSwitcherAction(_ command: SystemWindowCommand) -> [DesktopEffect] { performSwitcherAction(command, on: interactionMode[case: \.switcher]?.selectedCandidate) }

    private mutating func performSwitcherAction(_ command: SystemWindowCommand, on candidate: SwitcherCandidate?) -> [DesktopEffect] {
        switch (candidate, command, candidate?.application?.running) {
        case _ where candidate?.windowActions.contains(command) != true: []
        case (.window(let window), _, _): execute(.system(command: command), on: current(window))
        case (_, .hide, let application?): [.hideApplication(application)]
        case (_, .quit, let application?): [.quitApplication(application)]
        default: []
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
            return window.map { window in (isScratchpad(window.id) || stash[id: window.id] != nil ? nil : key.surface, revealSwitcherWindow(window, in: key)) } ?? (nil, [])
        case (nil, _): return (nil, [])
        }
    }

    private mutating func revealSwitcherWindow(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?) -> [DesktopEffect] {
        windows[window.id]?.isHidden = false
        windows[window.id]?.isMinimized = false
        let isSeparate = isScratchpad(window.id) || stash[id: window.id] != nil
        let dedicated = key.flatMap { key in !isSeparate && isWorkspaceVisible(workspaceKey(on: key.surface)) ? key : nil }
        return dedicated.map { key in
            let tabs = zoneTabs.filter { slot, group in slot.surface == key.surface && group.windowIDs.contains(window.id) }
            tabs.forEach { slot, group in zoneTabs[slot] = group.adding(window.id) }
            return activateWorkspace(key, selecting: window.id)
        } ?? (revealStash([(window.id, .revealed)]) + (isParked(window.id) ? [.unparkWindow(window: window, targetSpaceID: key?.surface.spaceID ?? activeSpaceID)] : []) + focus(window.id))
    }
}
