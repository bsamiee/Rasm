internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Containers
internal import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

private struct WindowObservation {
    let window: WindowSnapshot
    let previous: WindowSnapshot?
    let reportedMembership: Bool
    let retiredSurface: ZoneSurfaceKey?
    let retirement: [DesktopEffect]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [OBSERVATION]

    mutating func observe(_ snapshots: [WindowSnapshot]) -> [DesktopEffect] {
        let observations = snapshots.reversed().lazy.uniqued(on: \.id).reversed().map { ingest($0) }
        let updates = observations.map { observation in
            let window = observation.window
            let previous = observation.previous
            let home = managed[window.id]?.home
            let destination = observation.reportedMembership ? workspaceKey(for: window) : home
            let oldHome = destination.flatMap { key in rehome(window.id, to: key) }
            let ruled = applyRules(to: window, since: previous?.ruleTarget)
            let currentHome = managed[window.id]?.home
            let isUnchanged = previous.map { prior in
                (prior.isHidden, prior.isMinimized, prior.isFullscreen, prior.isSticky, prior.tabGroupID, prior.nativeMembershipConfirmed) == (
                    window.isHidden, window.isMinimized, window.isFullscreen, window.isSticky, window.tabGroupID, window.nativeMembershipConfirmed
                ) && prior.ruleTarget == window.ruleTarget
            }
            let needsLayout = home != currentHome || isUnchanged != true
            let resizing: [DesktopEffect] =
                switch previous {
                case let prior? where !needsLayout && observation.reportedMembership: followNativeResize(of: window, after: prior.frame)
                default: []
                }
            let departed = oldHome.flatMap { key in key.surface == currentHome?.surface ? nil : key.surface }
            let arrival = needsLayout ? currentHome : nil
            return (id: window.id, arrival: arrival, obsolete: [observation.retiredSurface, departed].compactMap(\.self), effects: ruled + resizing)
        }
        let membership = observations.first { observation in observation.window.nativeMembershipConfirmed && observation.previous?.nativeMembershipConfirmed == false }
        let deferred = membership.map { _ in restoreDeferredStash() } ?? []
        let priorPlacements = pendingWorkspacePlacement?.usedWindows ?? [:]
        let placement = reconcileWorkspacePlacement()
        let restoring = Set(pendingWorkspacePlacement?.usedWindows.compactMap { id, rank in priorPlacements[id] == rank ? nil : id } ?? [])
        let inserted = observations.compactMap { $0.previous == nil ? windows[$0.window.id] : nil }
        let attached = attachedTabs(among: inserted)
        let defaults = inserted.flatMap { window in window.isVisible && !window.isFullscreen && !restoring.contains(window.id) && !attached.contains(window.id) ? placeNewWindow(window) : [] }
        let arrivals = updates.compactMap { update in
            update.arrival.flatMap { key in windows[update.id].map { window in (key, window) } }.flatMap { key, window -> ZoneSurfaceKey? in
                seed([window], in: key)
                return workspaceKey(for: window) == key || restoring.contains(update.id) ? key.surface : nil
            }
        }
        let affected = OrderedSet(chain(updates.lazy.flatMap(\.obsolete), arrivals))
        let layout = affected.flatMap { surface in reconcile(workspaceKey(on: surface), retainingFramesOf: restoring) }
        let effects = updates.flatMap(\.effects).compactMap { effect -> DesktopEffect? in
            switch effect {
            case .writeFrames(let requests) where !restoring.isEmpty:
                let remaining = requests.filter { request in !restoring.contains(.init(rawValue: request.windowID)) }
                return remaining.isEmpty ? nil : .writeFrames(remaining)
            default: return effect
            }
        }
        return [observations.flatMap(\.retirement), effects, deferred, placement, defaults, layout].flatMap(\.self)
    }

    private func attachedTabs(among inserted: [WindowSnapshot]) -> Set<WindowSnapshot.ID> {
        let tabs = inserted.filter { $0.tabGroupID != nil }
        let ids = Set(tabs.lazy.map(\.id))
        let existing: Set<NativeTabGroup> = ids.isEmpty ? [] : Set(windows.values.lazy.filter { !ids.contains($0.id) }.compactMap(\.nativeTabGroup))
        let (fresh, attached) = tabs.partitioned { $0.nativeTabGroup.map(existing.contains) == true }
        let visible = fresh.filter { $0.isVisible && !$0.isFullscreen && stash[id: $0.id] == nil }
        let background = visible.grouped(by: workspaceKey(for:)).flatMap { key, members -> Set<WindowSnapshot.ID> in
            switch key {
            case let key? where display(uuid: key.surface.displayUUID) != nil: backgroundNativeTabs(in: members.sorted(by: Self.precedes), focused: layoutWorkspaces[key]?.focused)
            default: []
            }
        }
        return Set(chain(attached.lazy.map(\.id), background))
    }

    private mutating func ingest(_ snapshot: WindowSnapshot) -> WindowObservation {
        let nativeMembershipConfirmed = snapshot.nativeMembershipConfirmed
        let replaced = windows[snapshot.id].map(snapshot.continues) == false
        let retiredSurface = replaced ? managed[snapshot.id]?.home?.surface : nil
        let retired = replaced ? forget(snapshot.id, reconciling: false) : []
        let previous = windows[snapshot.id]
        let home = managed[snapshot.id]?.home
        let isParked = self.isParked(snapshot.id)
        let parked = isParked ? home.flatMap { home in previous.map { prior in (surface: home.surface, window: prior) } } : nil
        let unconfirmed = isParked || nativeMembershipConfirmed ? nil : previous
        let window = snapshot.with { next in
            next.creationRank = previous?.creationRank ?? nextCreationRank
            next.instance = next.instance ?? previous?.instance
            next.process = next.process ?? previous?.process
            next.ownerConnection = next.ownerConnection ?? previous?.ownerConnection
            next.stickyByRule = previous?.stickyByRule
            next.isSticky = next.stickyByRule ?? next.isSticky
            next.spaceID = parked?.surface.spaceID ?? unconfirmed?.spaceID ?? next.spaceID
            next.displayID = parked.map { parked in display(uuid: parked.surface.displayUUID)?.id ?? parked.window.displayID } ?? unconfirmed?.displayID ?? next.displayID
            next.frame = parked?.window.frame ?? next.frame
            next.nativeMembershipConfirmed = parked?.window.nativeMembershipConfirmed ?? next.nativeMembershipConfirmed
            next.isHidden = parked?.window.isHidden ?? next.isHidden
        }
        windows[window.id] = window
        nextCreationRank = max(nextCreationRank, window.creationRank + 1)
        return WindowObservation(window: window, previous: previous, reportedMembership: nativeMembershipConfirmed, retiredSurface: retiredSurface, retirement: retired)
    }

    private mutating func applyRules(to window: WindowSnapshot, since previous: RuleTarget?) -> [DesktopEffect] {
        let matched = rules.matching(window.ruleTarget, since: previous).filter { rule in !rule.outcome.isOneShot || consumedOneShotRuleIDs.insert(rule.id).inserted }
        return matched.map(\.outcome).flatMap { (outcome: WindowRuleOutcome) -> [DesktopEffect] in
            let opacity = outcome.opacity.map { value in Float(min(max(policy.minimumRuleOpacity, value), 1)) }
            windows[window.id] = windows[window.id]?.with { next in
                next.opacity = opacity ?? next.opacity
                next.stickyByRule = outcome.stickyAcrossSpaces ?? next.stickyByRule
                next.isSticky = next.stickyByRule ?? next.isSticky
            }
            let scratchName = outcome.scratchpadName.flatMap { name in name.isEmpty ? nil : name }
            switch scratchName {
            case let name?:
                let previous = managed.compactMap { id, held in id != window.id && held.scratchpads.contains(name) ? id : nil }
                previous.forEach { managed[$0]?.scratchpads.remove(name) }
                managed[window.id, default: ManagedWindow()].scratchpads.insert(name)
            case nil: break
            }
            let updated = managed[window.id]?.home.map { key in
                let target = outcome.workspaceSlot.map { slot in LogicalWorkspaceKey(surface: key.surface, slot: max(1, slot)) } ?? key
                rehome(window.id, to: target)
                var workspace = layoutWorkspaces[target] ?? LogicalWorkspace(policy: policy)
                workspace.tiling =
                    outcome.manageFloating.map { floating in (workspace.tiling.states[window.id] == .floating) == floating ? workspace.tiling : workspace.tiling.togglingFloating(window.id) }
                    ?? workspace.tiling
                layoutWorkspaces[target] = workspace
                seed(windows[window.id].map { current in [current] } ?? [], in: target)
                return target
            }
            let scratchPark =
                scratchName.flatMap { _ in updated }.map { key -> [DesktopEffect] in
                    let (wasHidden, isCovered) = (windows[window.id]?.isHidden, !isWorkspaceVisible(key))
                    windows[window.id]?.isHidden = isCovered || wasHidden == true
                    return isCovered && wasHidden == false ? [parking(window)] : []
                } ?? []
            let commands: [WindowCommand] = [outcome.displayIndex.map { index in .display(.index(slot: index)) }, outcome.zoneIndex.map { index in .place(.zone(index: index)) }, outcome.command]
                .compactMap(\.self)
            let appearance = opacity.map { [window.settingAlpha($0)] } ?? []
            return appearance + scratchPark + commands.flatMap { command in execute(command, on: windows[window.id]) }
        }
    }

    mutating func restack(_ front: [WindowSnapshot.ID]) -> [DesktopEffect] {
        let listed = Dictionary(zip(front, 0...), uniquingKeysWith: min)
        let behind = windows.values.filter { window in listed[window.id] == nil }.sorted { lhs, rhs in (lhs.stackingOrder, lhs.id) < (rhs.stackingOrder, rhs.id) }
        let ranks = listed.merging(zip(behind.map(\.id), front.count...)) { listed, _ in listed }
        windows = windows.mapValues { window in window.with { window in window.stackingOrder = ranks[window.id] ?? window.stackingOrder } }
        return []
    }

    mutating func observe(_ event: WindowServerEvent) -> [DesktopEffect] {
        switch event {
        case .window(let number, .destroyed): forget(.init(rawValue: number))
        case .window(let number, .hidden): conceal(.init(rawValue: number))
        case .window(let number, .shown): admit(.init(rawValue: number)) { window in window.isHidden = false }
        case .window(_, .addedToSpace): restoreDeferredStash()
        case .window(let number, .created): admit(.init(rawValue: number))
        case .window(_, .removedFromSpace), .window(_, .moved), .window(_, .resized), .window(_, .titleChanged), .window(_, .reordered): []
        case .activeSpaceChanged: cancelStripSwipe() + restoreDeferredStash() + reconcileVisibleWorkspaces()
        case .frontmostApplicationChanged(let pid): revealStash(of: pid, process: frontmostPID == pid ? frontmost?.process : nil, bundleID: frontmostPID == pid ? frontmost?.bundleIdentifier : nil)
        case .missionControlChanged(let isActive): cover(isActive)
        case .secureInputChanged(enabled: true): interruptInput()
        case .secureInputChanged(enabled: false): []
        case .application(let pid, let isResponsive): mark(pid, isResponsive: isResponsive)
        }
    }

    private mutating func cover(_ isMissionControlActive: Bool) -> [DesktopEffect] {
        self.isMissionControlActive = isMissionControlActive
        return isMissionControlActive ? interruptInput() : reconcileVisibleWorkspaces()
    }

    private mutating func mark(_ pid: pid_t, isResponsive: Bool) -> [DesktopEffect] {
        unresponsive = isResponsive ? unresponsive.subtracting([pid]) : unresponsive.union([pid])
        return []
    }

    private mutating func admit(_ windowID: WindowSnapshot.ID, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        windows[windowID] = isParked(windowID) ? windows[windowID] : windows[windowID]?.with(patch)
        let arrival = windows[windowID].flatMap { window in workspaceKey(for: window).map { key in (window, key) } }
        return arrival.map { window, key -> [DesktopEffect] in
            let home = managed[windowID]?.home ?? key
            managed[windowID, default: ManagedWindow()].home = home
            seed(home == key ? [window] : [], in: key)
            return isParked(windowID) || home == key ? reconcile(workspaceKey(on: key.surface)) : []
        } ?? []
    }

    private mutating func conceal(_ windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        switch windows[windowID] {
        case let window? where (!window.isHidden || focusedWindowID == windowID) && !isParked(windowID):
            let interaction = retireInteraction(involving: windowID)
            windows[windowID]?.isHidden = true
            return interaction + (focusedWindowID == windowID ? observeFocus(nil) : []) + (managed[windowID]?.home.map { key in reconcile(key) } ?? [])
        case .some, nil: return []
        }
    }

    private mutating func forget(_ windowID: WindowSnapshot.ID, reconciling: Bool = true) -> [DesktopEffect] {
        let interaction = retireInteraction(involving: windowID)
        forgetStash([windowID])
        hover.window = hover.window == windowID ? nil : hover.window
        windows[windowID] = nil
        moveZoneTab(windowID)
        let home = managed.removeValue(forKey: windowID)?.home
        evict(windowID, from: home)
        let layout = home.map { key in reconciling ? reconcile(workspaceKey(on: key.surface)) : [] } ?? []
        return interaction + (focusedWindowID == windowID ? observeFocus(nil) : []) + layout
    }

    @discardableResult mutating func rehome(_ windowID: WindowSnapshot.ID, to destination: LogicalWorkspaceKey) -> LogicalWorkspaceKey? {
        let departed = managed[windowID]?.home
        switch departed {
        case destination?: return nil
        case let key? where layoutWorkspaces[key]?.tiling.states[windowID] == .floating: layoutWorkspaces[destination] = floating(windowID, in: destination)
        default: break
        }
        managed[windowID, default: ManagedWindow()].home = destination
        evict(windowID, from: departed)
        return departed
    }

    func floating(_ id: WindowSnapshot.ID, in key: LogicalWorkspaceKey) -> LogicalWorkspace {
        (layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)).with { workspace in workspace.tiling = workspace.tiling.settingState(.floating, for: id) }
    }

    private mutating func evict(_ windowID: WindowSnapshot.ID, from key: LogicalWorkspaceKey?) {
        key.map { key in
            layoutWorkspaces[key] = layoutWorkspaces[key].map { workspace in
                workspace.mapLayouts { layout in LogicalWorkspace.Layout(mode: layout.mode, tiling: layout.tiling.removing(windowID), strip: layout.strip.retaining { member in member != windowID }) }
                    .with { next in
                        next.focused = workspace.focused == windowID ? nil : workspace.focused
                        next.stripMotion = next.strip == workspace.strip ? workspace.stripMotion : nil
                    }
            }
        }
    }

    // --- [FOCUS]

    mutating func rejectFocus(_ id: WindowSnapshot.ID, restoring previous: Self) -> LogicalWorkspaceKey? {
        switch (windows[id], previous.windows[id]) {
        case (let window?, let prior?) where window.isSameOccupant(as: prior):
            windows[id] = window.with { window in (window.isHidden, window.isMinimized) = (prior.isHidden, prior.isMinimized) }
            zoneTabs = zoneTabs.mapKeyedValues { slot, group in
                switch previous.zoneTabs[slot] {
                case let prior? where group.active == id && prior.members == group.members: prior
                default: group
                }
            }
            return workspaceKey(for: window).flatMap { key in
                switch layoutWorkspaces[key] {
                case let current? where current.focused == id:
                    let remembered = (previous.layoutWorkspaces[key]?.focused ?? previous.focusedWindowID).flatMap { id in windows[id] }
                    let member = remembered.flatMap { candidate in previous.windows[candidate.id].map(candidate.isSameOccupant) == true && workspaceKey(for: candidate) == key ? candidate.id : nil }
                    layoutWorkspaces[key] = member.map { selected in rememberingLayoutFocus(selected, in: current, on: key) } ?? current
                    layoutWorkspaces[key]?.focused = member
                    return key
                default: return nil
                }
            }
        default: return nil
        }
    }

    mutating func observeFrontmost(_ change: Result<RunningApplication?, ApplicationError>) -> [DesktopEffect] {
        switch change {
        case .failure(let error):
            focusFailure = .application(error)
            return []
        case .success(let application):
            let activated = application.flatMap { $0.process == frontmost?.process ? nil : $0 }
            (frontmost, focusFailure) = (application, nil)
            let focus = focusedWindow?.process == application?.process && focusedWindow?.pid == application?.process.pid ? [] : observeFocus(nil)
            return focus + (activated.map { revealStash(of: $0.process.pid, process: $0.process, bundleID: $0.bundleIdentifier) } ?? [])
        }
    }

    mutating func observeFocus(_ result: Result<WindowSnapshot.ID?, WindowControlError>) -> [DesktopEffect] {
        focusFailure = result.failure
        return result.success.map { id in observeFocus(id) } ?? []
    }

    mutating func observeFocus(_ candidate: WindowSnapshot.ID?) -> [DesktopEffect] {
        let selected = candidate.flatMap { windows[$0] }.flatMap { window in
            window.isVisible && (frontmostPID == nil || window.pid == frontmostPID) && !isParked(window.id) && window.nativeMembershipConfirmed
                && (window.isSticky || workspaceKey(for: window).map(isWorkspaceVisible) != false) ? window : nil
        }
        let previous = focusedWindowID
        promote(selected?.id)
        let layout: [DesktopEffect]
        switch (selected, selected.flatMap(workspaceKey(for:))) {
        case (let window?, let key?) where layoutWorkspaces[key]?.stripMotion == nil && interactionMode[case: \.swiping]?.workspace != key:
            let current = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
            let focused = rememberingLayoutFocus(window.id, in: current, on: key)
            layoutWorkspaces[key] = focused
            layout = focused != current ? reconcile(key) : []
        default: layout = []
        }
        return (previous == selected?.id ? [] : previous.map { id in revealStash([(id, .hidden)]) } ?? []) + layout
    }

    func rememberingLayoutFocus(_ id: WindowSnapshot.ID, in current: LogicalWorkspace, on key: LogicalWorkspaceKey) -> LogicalWorkspace {
        let shown = (current.mode ?? policy.defaultLayoutMode) == .strip ? projection(for: key, using: current) : nil
        let strip = shown.flatMap { shown in
            shown.strip.map { strip in strip.focusing(id) }.flatMap { focused in
                fitted(current.strip, to: shown.bounds).focusing(id).following(focused.activeMember == id ? focused.focusingColumn() : focused)
            }
        }
        return current.with { next in (next.focused, next.tiling, next.strip) = (id, current.tiling.focusing(id), strip ?? current.strip.focusing(id)) }
    }
}
