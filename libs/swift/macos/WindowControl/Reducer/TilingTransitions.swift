internal import Algorithms
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Tagged
internal import WindowLayout
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct StripSwipeState: Equatable, Sendable {
    let deviceID: UInt64
    let spaceID: Tagged<Space, UInt64>
    let initialViewport: ViewportState
    let originCentroid: CGPoint
    let latestCentroid: CGPoint
    let velocity: Double
}

extension DesktopState {
    // --- [COMMANDS]

    mutating func tile(_ command: WindowCommand, on target: WindowTarget) -> [DesktopEffect] {
        let window = resolveWindow(for: target)
        let gap = policy.padding.windowGap
        return switch (command, window, canvas(of: window?.spaceID ?? activeSpaceID)) {
        case (_, _, nil): []
        case let (.tileFocus(direction), _?, (spaceID, .strip, _, bounds)?):
            edit(\.stripWorkspaces, in: spaceID) { strip in
                strip.focusingColumn(strip.viewport.activeColumnIndex + direction.step.dx, viewportWidth: bounds.width, gap: gap, alignment: .onOverflow).focusingMember(direction: direction)
            } + focus(stripWorkspaces[spaceID]?.activeMember)
        case let (.tileFocus(direction), window?, (spaceID, _, _, bounds)?):
            tilingWorkspaces[spaceID]?.neighbor(of: window.id, direction: direction, in: bounds, gap: gap).map { neighbor in
                edit(\.tilingWorkspaces, in: spaceID) { tiling in tiling.focusingMember(neighbor) } + focus(neighbor)
            } ?? []
        case let (.tileSwap(direction), _?, (spaceID, .strip, _, _)?), let (.tileMove(direction), _?, (spaceID, .strip, _, _)?):
            edit(\.stripWorkspaces, in: spaceID) { strip in strip.movingActiveColumn(by: direction.step.dx) }
        case let (.tileSwap(direction), window?, (spaceID, _, _, bounds)?), let (.tileMove(direction), window?, (spaceID, _, _, bounds)?):
            edit(\.tilingWorkspaces, in: spaceID) { tiling in tiling.moving(window.id, direction: direction, in: bounds, gap: gap) }
        case let (.tilePromote, window?, (spaceID, _, _, _)?): edit(\.tilingWorkspaces, in: spaceID) { tiling in tiling.promoting(window.id) }
        case let (.tileToggleFloat, window?, (spaceID, _, _, _)?): edit(\.tilingWorkspaces, in: spaceID, seeding: TilingWorkspace()) { tiling in tiling.togglingFloating(window.id) }
        case (.tileFocus, nil, _), (.tileSwap, nil, _), (.tileMove, nil, _), (.tilePromote, nil, _), (.tileToggleFloat, nil, _): []
        case let (.tileBalance, _, (spaceID, _, _, _)?): edit(\.tilingWorkspaces, in: spaceID) { tiling in tiling.balancing() }
        case let (.tileFlatten, _, (spaceID, _, _, _)?): edit(\.tilingWorkspaces, in: spaceID) { tiling in tiling.flattening() }
        case let (.tileLayout(style), _, (spaceID, _, _, _)?): edit(\.tilingWorkspaces, in: spaceID) { tiling in tiling.settingContainerStyle(style) }
        case let (.stripMove(offset), _, (spaceID, _, _, _)?): edit(\.stripWorkspaces, in: spaceID) { strip in strip.movingActiveColumn(by: offset) }
        case let (.stripResize(size), _, (spaceID, _, _, _)?): edit(\.stripWorkspaces, in: spaceID) { strip in strip.resizingActiveColumn(to: size) }
        case let (.stripCenter, _, (spaceID, _, _, bounds)?): edit(\.stripWorkspaces, in: spaceID) { strip in strip.centeringActiveColumn(viewportWidth: bounds.width, gap: gap) }
        case let (.stripToggleTabbed, _, (spaceID, _, _, _)?): edit(\.stripWorkspaces, in: spaceID) { strip in strip.togglingActiveColumnTabbed() }
        case let (.stripConsume(direction), _, (spaceID, _, _, _)?): edit(\.stripWorkspaces, in: spaceID) { strip in strip.consumingNeighbor(direction: direction) }
        case let (.stripExpel, _, (spaceID, _, _, _)?): edit(\.stripWorkspaces, in: spaceID) { strip in strip.expellingActiveMember() }
        case (.place, _, _), (.custom, _, _), (.cycle, _, _), (.snapEdge, _, _), (.zone, _, _), (.zoneSpan, _, _), (.switcherMove, _, _), (.switcherAction, _, _), (.display, _, _), (.space, _, _),
            (.system, _, _), (.stash, _, _), (.unstash, _, _), (.undo, _, _), (.initial, _, _), (.paired, _, _), (.tileAll, _, _), (.cascadeAll, _, _):
            []
        }
    }

    mutating func drop(_ zone: DropZone, dragging windowID: WindowSnapshot.ID, at cursor: CGPoint) -> [DesktopEffect] {
        let target = windows[windowID].flatMap { dragged in
            orderedWindows.first { window in window.id != windowID && window.spaceID == dragged.spaceID && window.isVisible && window.frame.contains(cursor) }
        }
        return target.map { target in edit(\.tilingWorkspaces, in: target.spaceID, seeding: TilingWorkspace()) { tiling in tiling.applyingDrop(zone, dragged: windowID, onto: target.id) } } ?? []
    }

    // --- [LAYOUT]

    mutating func setLayoutMode(_ mode: LayoutMode, for spaceID: Tagged<Space, UInt64>) -> [DesktopEffect] {
        layoutModes[spaceID] = mode
        return seed(orderedWindows.filter { window in window.spaceID == spaceID && window.isVisible }, in: spaceID, beside: nil)
    }

    mutating func reconcile(_ spaceID: Tagged<Space, UInt64>?) -> [DesktopEffect] {
        let gap = policy.padding.windowGap
        let layout: (display: DisplayFrame, frames: [WindowSnapshot.ID: CGRect], peeks: [StripEdgePeek])? =
            switch canvas(of: spaceID) {
            case nil: nil
            case let (_, .float, display, _)?: (display, [:], [])
            case let (space, .strip, display, bounds)?:
                stripWorkspaces[space].map { strip in (display, strip.resolveLayout(in: bounds, gap: gap, columnGap: gap), strip.edgePeeks(in: bounds, gap: gap)) } ?? (display, [:], [])
            case let (space, .bsp, display, bounds)?, let (space, .dwindle, display, bounds)?, let (space, .containers, display, bounds)?:
                (display, tilingWorkspaces[space].flatMap { tiling in tiling.root?.resolveFrames(in: bounds, gap: gap).filter { id, _ in !tiling.floating.contains(id) } } ?? [:], [])
            }
        return layout.map { (display: DisplayFrame, frames: [WindowSnapshot.ID: CGRect], peeks: [StripEdgePeek]) -> [DesktopEffect] in
            commitFrames(frames, on: display, history: .skip)
                + (spaceID == activeSpaceID ? [peeks.isEmpty ? DesktopEffect.hideStripEdgePeeks : .presentStripEdgePeeks(peeks: peeks, displayBounds: display.bounds)] : [])
        } ?? []
    }

    private mutating func edit<Workspace>(
        _ workspaces: WritableKeyPath<Self, [Tagged<Space, UInt64>: Workspace]>, in spaceID: Tagged<Space, UInt64>, seeding initial: Workspace? = nil, _ transform: (Workspace) -> Workspace
    ) -> [DesktopEffect] {
        (self[keyPath: workspaces][spaceID] ?? initial).map { workspace in
            self[keyPath: workspaces][spaceID] = transform(workspace)
            return reconcile(spaceID)
        } ?? []
    }

    private mutating func seed(_ arrivals: [WindowSnapshot], in spaceID: Tagged<Space, UInt64>, beside anchor: WindowSnapshot.ID?) -> [DesktopEffect] {
        let fresh = arrivals.filter { window in !layoutHolds(window) }
        let mode = layoutMode(for: spaceID)
        let tiled = { (tiling: TilingWorkspace<WindowSnapshot.ID>) -> TilingWorkspace<WindowSnapshot.ID> in
            fresh.reduce(tiling) { tiling, window in tiling.inserting(window.id, beside: anchor, axis: mode == .dwindle ? LayoutAxis(splitting: window.frame) : .horizontal) }
        }
        return switch mode {
        case .float: reconcile(spaceID)
        case .bsp, .dwindle: edit(\.tilingWorkspaces, in: spaceID, seeding: TilingWorkspace(), tiled)
        case .containers:
            edit(\.tilingWorkspaces, in: spaceID, seeding: TilingWorkspace()) { tiling in
                let style: ContainerStyle =
                    switch tiling.root {
                    case .container(let current, _, _, _): current
                    case .split, .leaf, nil: .tiles
                    }
                return tiled(tiling).settingContainerStyle(style)
            }
        case .strip: edit(\.stripWorkspaces, in: spaceID, seeding: StripWorkspace()) { strip in fresh.reduce(strip) { strip, window in strip.insertingColumn(StripColumn(members: [window.id])) } }
        }
    }

    private func layoutHolds(_ window: WindowSnapshot) -> Bool {
        switch layoutMode(for: window.spaceID) {
        case .float: true
        case .bsp, .dwindle, .containers: tilingWorkspaces[window.spaceID]?.contains(window.id) == true
        case .strip: stripWorkspaces[window.spaceID]?.columns.contains { column in column.members.contains(window.id) } == true
        }
    }

    // --- [STRIP_SWIPE]

    mutating func beginStripSwipe(_ gesture: TrackpadGestureEvent, sign: Double) -> [DesktopEffect] {
        interactionMode =
            activeSpaceID.flatMap { spaceID in
                shownStrip(spaceID).map { shown in
                    InteractionMode.swiping(
                        StripSwipeState(
                            deviceID: gesture.deviceID, spaceID: spaceID, initialViewport: shown.strip.viewport, originCentroid: gesture.centroid, latestCentroid: gesture.centroid,
                            velocity: sign * gesture.velocity * shown.width))
                }
            } ?? interactionMode
        return []
    }

    mutating func steerStrip(_ swipe: StripSwipeState, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.kind, gesture.phase, activeSpaceID == swipe.spaceID ? shownStrip(swipe.spaceID) : nil) {
        case (.swipe(.left, _), .began, _?), (.swipe(.right, _), .began, _?): []
        case let (.swipe(.left, _), .changed, shown?), let (.swipe(.right, _), .changed, shown?): dragStrip(swipe, to: gesture, over: shown.strip, width: shown.width)
        case let (.swipe(.left, _), .ended, shown?), let (.swipe(.right, _), .ended, shown?): releaseStrip(swipe, width: shown.width)
        case (.swipe, .cancelled, _), (.swipe(.up, _), _, _), (.swipe(.down, _), _, _), (.pinch, _, _), (.rotation, _, _), (_, _, nil): cancelStripSwipe()
        }
    }

    mutating func cancelStripSwipe() -> [DesktopEffect] {
        interactionMode[case: \.swiping].map { (swipe: StripSwipeState) -> [DesktopEffect] in
            interactionMode = .idle
            return edit(\.stripWorkspaces, in: swipe.spaceID) { strip in
                strip.scrolling(to: ViewportState(activeColumnIndex: swipe.initialViewport.activeColumnIndex, viewOffset: swipe.initialViewport.viewOffset))
            }
        } ?? []
    }

    mutating func centerStripColumn(_ columnID: UUID) -> [DesktopEffect] {
        let gap = policy.padding.windowGap
        let located = stripWorkspaces.firstNonNil { spaceID, strip in
            strip.columns.firstIndex { column in column.id == columnID }.flatMap { index in shownStrip(spaceID).map { shown in (spaceID: spaceID, index: index, width: shown.width) } }
        }
        return located.map { located in
            edit(\.stripWorkspaces, in: located.spaceID) { strip in strip.focusingColumn(located.index, viewportWidth: located.width, gap: gap, alignment: .center) }
                + focus(stripWorkspaces[located.spaceID]?.activeMember)
        } ?? []
    }

    private mutating func dragStrip(_ swipe: StripSwipeState, to gesture: TrackpadGestureEvent, over strip: StripWorkspace<WindowSnapshot.ID>, width: Double) -> [DesktopEffect] {
        let travel = CGVector(dx: swipe.latestCentroid.x - gesture.centroid.x, dy: swipe.latestCentroid.y - gesture.centroid.y)
        let distance = hypot(travel.dx, travel.dy)
        let limit = strip.focusingColumn(strip.columns.count - 1, viewportWidth: width, gap: policy.padding.windowGap, alignment: .leading).viewport.viewOffset
        let offset = policy.stripDynamics.rubberBand(swipe.initialViewport.viewOffset + (swipe.originCentroid.x - gesture.centroid.x) * width, within: 0...limit)
        interactionMode = .swiping(
            StripSwipeState(
                deviceID: swipe.deviceID, spaceID: swipe.spaceID, initialViewport: swipe.initialViewport, originCentroid: swipe.originCentroid, latestCentroid: gesture.centroid,
                velocity: distance > 0 ? gesture.velocity * width * travel.dx / distance : 0))
        return edit(\.stripWorkspaces, in: swipe.spaceID) { strip in strip.scrolling(to: ViewportState(activeColumnIndex: strip.viewport.activeColumnIndex, viewOffset: offset)) }
    }

    private mutating func releaseStrip(_ swipe: StripSwipeState, width: Double) -> [DesktopEffect] {
        let (gap, dynamics) = (policy.padding.windowGap, policy.stripDynamics)
        interactionMode = .idle
        return edit(\.stripWorkspaces, in: swipe.spaceID) { strip in strip.settling(velocity: swipe.velocity, viewportWidth: width, gap: gap, dynamics: dynamics) }
            + focus(stripWorkspaces[swipe.spaceID]?.activeMember)
    }

    private func shownStrip(_ spaceID: Tagged<Space, UInt64>) -> (strip: StripWorkspace<WindowSnapshot.ID>, width: Double)? {
        canvas(of: spaceID).flatMap { canvas -> (strip: StripWorkspace<WindowSnapshot.ID>, width: Double)? in
            switch (canvas.mode, stripWorkspaces[spaceID]) {
            case let (.strip, strip?) where !strip.columns.isEmpty: (strip, canvas.bounds.width)
            case (.strip, _), (.float, _), (.bsp, _), (.dwindle, _), (.containers, _): nil
            }
        }
    }

    // --- [WINDOW_LIFECYCLE]

    mutating func observe(_ snapshot: WindowSnapshot) -> [DesktopEffect] {
        let previous = windows[snapshot.id]
        let window = snapshot.with { next in next.creationRank = previous?.creationRank ?? nextCreationRank }
        windows[window.id] = window
        nextCreationRank = max(nextCreationRank, window.creationRank + 1)
        let ruled = applyRules(to: window, since: previous?.ruleTarget)
        let outlined =
            previous.map { prior in (prior.frame, prior.cornerRadii, prior.isHidden, prior.isMinimized) != (window.frame, window.cornerRadii, window.isHidden, window.isMinimized) } == true
            ? focusBorder(affecting: [window.id]) : []
        return switch previous {
        case nil: [.syncWindowNotifications(windows.keys.sorted())] + ruled + placeNewWindow(window.id) + admit(window.id)
        case let prior? where prior.spaceID != window.spaceID: ruled + outlined + evict(window.id, from: prior.spaceID) + admit(window.id)
        case .some: ruled + outlined
        }
    }

    mutating func observe(_ event: WindowServerEvent) -> [DesktopEffect] {
        switch event {
        case .windowDestroyed(let number): forget(.init(rawValue: number))
        case .windowHidden(let number): conceal(.init(rawValue: number))
        case .windowShown(let number): admit(.init(rawValue: number)) { window in window.isHidden = false } + focusBorder(affecting: [.init(rawValue: number)])
        case .windowAddedToSpace(let space, let number): admit(.init(rawValue: number)) { window in window.spaceID = .init(rawValue: space) } + restoreDeferredStash()
        case .windowRemovedFromSpace(let space, let number): evict(.init(rawValue: number), from: .init(rawValue: space))
        case .windowCreated(let number): [.syncWindowNotifications(windows.keys.sorted())] + admit(.init(rawValue: number))
        case .windowMoved(let number), .windowResized(let number), .windowTitleChanged(let number): focusBorder(affecting: [.init(rawValue: number)])
        case .windowReordered: refocus(frontmostWindow?.id)
        case .activeSpaceChanged: cancelStripSwipe() + restoreDeferredStash() + reconcile(activeSpaceID)
        case .frontmostApplicationChanged(let pid, _):
            refocus(orderedWindows.first { window in window.pid == pid && window.isVisible }?.id) + revealStash(of: pid, bundleID: windows.values.first { window in window.pid == pid }?.bundleID)
        case .missionControlChanged(active: true): exitInteractionMode() + [.hideFocusBorder, .hideStripEdgePeeks]
        case .missionControlChanged(active: false): [focusBorder] + reconcile(activeSpaceID)
        case .secureInputChanged(enabled: true): exitInteractionMode()
        case .secureInputChanged(enabled: false): []
        case .applicationUnresponsive(let pid, _): focusedWindowID.flatMap { id in windows[id]?.pid } == pid ? [.hideFocusBorder] : []
        case .applicationResponsive(let pid, _): focusedWindowID.flatMap { id in windows[id]?.pid } == pid ? [focusBorder] : []
        }
    }

    private mutating func admit(_ windowID: WindowSnapshot.ID, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        windows[windowID] = windows[windowID].map { window in window.with(patch) }
        return switch windows[windowID] {
        case let window? where window.isVisible && !layoutHolds(window): seed([window], in: window.spaceID, beside: focusedWindowID)
        case .some, nil: []
        }
    }

    private mutating func evict(_ windowID: WindowSnapshot.ID, from spaceID: Tagged<Space, UInt64>) -> [DesktopEffect] {
        tilingWorkspaces[spaceID] = tilingWorkspaces[spaceID]?.removing(windowID)
        stripWorkspaces[spaceID] = stripWorkspaces[spaceID]?.removingWindow(windowID)
        return reconcile(spaceID)
    }

    private mutating func conceal(_ windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        windows[windowID]?.isHidden = true
        return switch focusedWindowID {
        case windowID: refocus(frontmostWindow?.id)
        case .some, nil: []
        }
    }

    private mutating func forget(_ windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        let released = forgetStash([windowID])
        let concealed = conceal(windowID)
        let removed = windows.removeValue(forKey: windowID)
        ledger = ledger.removing(windowID)
        zoneTabs = zoneTabs.compactMapValues { group in group.retaining { id in id != windowID } }
        virtualWorkspaces = virtualWorkspaces.mapValues { ids in ids.subtracting([windowID]) }
        scratchpads = scratchpads.filter { _, id in id != windowID }
        return released + concealed + (removed.map { (window: WindowSnapshot) -> [DesktopEffect] in [.syncWindowNotifications(windows.keys.sorted())] + evict(windowID, from: window.spaceID) } ?? [])
    }

    private mutating func refocus(_ next: WindowSnapshot.ID?) -> [DesktopEffect] {
        switch (exchange(&focusedWindowID, with: next), next) {
        case let (previous?, next) where previous != next: revealStash([(previous, .hidden)]) + [focusBorder]
        case (.some, _), (nil, _): [focusBorder]
        }
    }

    private mutating func applyRules(to window: WindowSnapshot, since previous: RuleTarget?) -> [DesktopEffect] {
        let matched = (previous == window.ruleTarget ? [] : rules.matching(window.ruleTarget, since: previous)).filter { rule in !(rule.outcome.isOneShot && consumedOneShotRuleIDs.contains(rule.id)) }
        consumedOneShotRuleIDs.formUnion(matched.filter(\.outcome.isOneShot).map(\.id))
        return matched.map(\.outcome).flatMap { (outcome: WindowRuleOutcome) -> [DesktopEffect] in
            let opacity = outcome.opacity.map { value in Float(value.clamped(to: 0.05...1)) }
            let slot = outcome.spaceIndex.map { index in Tagged<VirtualWorkspace, Int>(rawValue: max(1, index)) }
            windows[window.id] = windows[window.id]?.with { next in
                next.opacity = opacity ?? next.opacity
                next.isSticky = outcome.stickyAcrossSpaces ?? next.isSticky
            }
            tilingWorkspaces[window.spaceID] =
                outcome.manageFloating.map { floating in
                    let tiling = tilingWorkspaces[window.spaceID] ?? TilingWorkspace()
                    return tiling.floating.contains(window.id) == floating ? tiling : tiling.togglingFloating(window.id)
                } ?? tilingWorkspaces[window.spaceID]
            scratchpads.merge(outcome.scratchpadName.flatMap { name in name.isEmpty ? nil : [name: window.id] } ?? [:]) { _, latest in latest }
            virtualWorkspaces.merge(slot.map { slot in [slot: [window.id]] } ?? [:]) { held, added in held.union(added) }
            let away = slot.map { slot in slot != activeVirtualWorkspace } == true && windows[window.id]?.isSticky == false
            let commands: [WindowCommand] = [outcome.displayIndex.map { index in .display(selector: .index(slot: index)) }, outcome.zoneIndex.map { index in .zone(index: index) }, outcome.command]
                .compactMap(\.self)
            return (opacity.map { alpha in [DesktopEffect.setWindowAlpha(windowID: window.id, alpha: alpha)] } ?? []) + (away ? [parking(window)] : [])
                + commands.flatMap { command in execute(command, on: .window(id: window.id)) }
        }
    }

    // --- [VIRTUAL_WORKSPACES]

    mutating func switchVirtualWorkspace(to slot: Tagged<VirtualWorkspace, Int>) -> [DesktopEffect] {
        let assigned = Set(virtualWorkspaces.values.joined())
        let source = exchange(&activeVirtualWorkspace, with: max(1, slot))
        virtualWorkspaces[source, default: []].formUnion(windows.values.filter { window in window.isVisible && !window.isSticky && !assigned.contains(window.id) }.map(\.id))
        let (outgoing, incoming) = (virtualWorkspaces[source] ?? [], virtualWorkspaces[activeVirtualWorkspace] ?? [])
        let parked: [DesktopEffect] = outgoing.subtracting(incoming).sorted().compactMap { id in windows[id] }.filter { window in !window.isSticky }.map { window in parking(window) }
        let unparked: [DesktopEffect] = incoming.subtracting(outgoing).sorted().filter { id in windows[id] != nil }.map { id in .unparkWindow(windowID: id, targetSpaceID: activeSpaceID) }
        let toast = DesktopEffect.flashToast(title: String(localized: "Workspace \(activeVirtualWorkspace.rawValue)"), subtitle: nil, displayID: activeDisplayID)
        return parked + unparked + (source == activeVirtualWorkspace ? [] : [toast])
    }

    mutating func toggleScratchpad(named name: String) -> [DesktopEffect] {
        switch scratchpads[name].flatMap({ id in windows[id] }) {
        case let window? where !window.isHidden && window.id == focusedWindowID: [parking(window)] + conceal(window.id)
        case let window?: [.unparkWindow(windowID: window.id, targetSpaceID: activeSpaceID)] + focus(window.id) { shown in shown.isHidden = false }
        case nil: []
        }
    }

    private func parking(_ window: WindowSnapshot) -> DesktopEffect {
        .parkWindow(windowID: window.id, pid: window.pid, originalFrame: window.frame, displayBounds: display(for: window)?.bounds ?? .zero, currentSpaceID: activeSpaceID)
    }
}
