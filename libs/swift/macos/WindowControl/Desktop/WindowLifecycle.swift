internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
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
        let inserted = observations.filter { observation in observation.previous == nil }
        let newIDs = Set(inserted.map(\.window.id))
        let defaults = inserted.flatMap { observation -> [DesktopEffect] in
            let id = observation.window.id
            let opening =
                windows[id].map { current in
                    let attached =
                        current.tabGroupID.map { group in
                            windows.values.contains { peer in (peer.pid, peer.process, peer.tabGroupID) == (current.pid, current.process, group) && !newIDs.contains(peer.id) }
                                || workspaceKey(for: current).flatMap { key in projection(for: key)?.nativeTabs.contains(id) } == true
                        } ?? false
                    return current.isVisible && !current.isFullscreen && !attached
                } == true
            return !restoring.contains(id) && opening ? placeNewWindow(id) : []
        }
        var affected = OrderedSet(updates.flatMap(\.obsolete))
        updates.forEach { update in
            let arrival = update.arrival.flatMap { key in windows[update.id].map { window in (key, window) } }.flatMap { key, window -> ZoneSurfaceKey? in
                seed([window], in: key)
                return workspaceKey(for: window) == key || restoring.contains(update.id) ? key.surface : nil
            }
            affected.formUnion([arrival].compactMap(\.self))
        }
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

    private mutating func ingest(_ snapshot: WindowSnapshot) -> WindowObservation {
        let nativeMembershipConfirmed = snapshot.nativeMembershipConfirmed
        let replaced = windows[snapshot.id].map(snapshot.continues) == false
        let retiredSurface = replaced ? managed[snapshot.id]?.home?.surface : nil
        let retired = replaced ? forget(snapshot.id, reconciling: false) : []
        let previous = windows[snapshot.id]
        let home = managed[snapshot.id]?.home
        let isParked = managed[snapshot.id]?.isParked == true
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
        let matched = (previous == window.ruleTarget ? [] : rules.matching(window.ruleTarget, since: previous)).filter { rule in
            !rule.outcome.isOneShot || consumedOneShotRuleIDs.insert(rule.id).inserted
        }
        return matched.map(\.outcome).flatMap { (outcome: WindowRuleOutcome) -> [DesktopEffect] in
            let opacity = outcome.opacity.map { value in Float(min(max(policy.minimumRuleOpacity, value), 1)) }
            windows[window.id] = windows[window.id]?.with { next in
                next.opacity = opacity ?? next.opacity
                next.stickyByRule = outcome.stickyAcrossSpaces ?? next.stickyByRule
                next.isSticky = next.stickyByRule ?? next.isSticky
            }
            let scratchName = outcome.scratchpadName.flatMap { name in name.isEmpty ? nil : name }
            managed = scratchName.map { name in assigningScratchpad(name, to: window.id) } ?? managed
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
        zoneTabs = zoneTabs.compactMapValues { group in group.retaining { id in id != windowID } }
        let home = managed.removeValue(forKey: windowID)?.home
        evict(windowID, from: home)
        let layout = home.map { key in reconciling ? reconcile(workspaceKey(on: key.surface)) : [] } ?? []
        return interaction + (focusedWindowID == windowID ? observeFocus(nil) : []) + layout
    }

    @discardableResult mutating func rehome(_ windowID: WindowSnapshot.ID, to destination: LogicalWorkspaceKey) -> LogicalWorkspaceKey? {
        let departed = managed[windowID]?.home.flatMap { home in home == destination ? nil : home }
        let isFloating = departed.map { key in layoutWorkspaces[key]?.tiling.states[windowID] == .floating } == true
        managed[windowID, default: ManagedWindow()].home = destination
        evict(windowID, from: departed)
        layoutWorkspaces[destination] = isFloating ? floating(windowID, in: destination) : layoutWorkspaces[destination]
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
                case let prior? where group.activeWindowID == id && prior.windowIDs == group.windowIDs: prior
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
        let selected = candidate.flatMap { id in
            windows[id].flatMap { window in
                window.isVisible && (frontmostPID == nil || window.pid == frontmostPID) && !isParked(id) && window.nativeMembershipConfirmed
                    && (window.isSticky || workspaceKey(for: window).map(isWorkspaceVisible) != false) ? window.id : nil
            }
        }
        let previous = focusedWindowID
        promote(selected)
        let layout =
            selected.flatMap { id -> [DesktopEffect]? in
                windows[id].flatMap { window in workspaceKey(for: window) }.flatMap { key in
                    let workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
                    let steering = interactionMode[case: \.swiping]?.workspace == key
                    return (workspace.stripMotion == nil && !steering ? workspace : nil).map { current in
                        let focused = rememberingLayoutFocus(id, in: current, on: key)
                        layoutWorkspaces[key] = focused
                        return focused != current ? reconcile(key) : []
                    }
                }
            } ?? []
        return (previous == selected ? [] : previous.map { id in revealStash([(id, .hidden)]) } ?? []) + layout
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
