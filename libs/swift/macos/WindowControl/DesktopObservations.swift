internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import Keyboard
internal import Processes
internal import Tagged
internal import WindowServer
internal import os

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OBSERVATIONS]

extension WindowServerSession {
    @MainActor static func workspaceEvents(excluding process: pid_t) -> some AsyncSequence<DesktopEvent, Never> & Sendable {
        let (fronts, front) = AsyncStream<DesktopEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let activation = NSWorkspace.shared.observe(\.frontmostApplication, options: [.initial, .new]) { workspace, change in
            let pid = (change.newValue ?? workspace.frontmostApplication)?.processIdentifier
            _ = pid == process ? nil : front.yield(.frontmostChanged(pid))
        }
        front.onTermination = { _ in activation.invalidate() }
        let (launches, launched) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let running = NSWorkspace.shared.observe(\.runningApplications, options: .initial) { _, _ in launched.yield() }
        launched.onTermination = { _ in running.invalidate() }
        let center = NSWorkspace.shared.notificationCenter
        let visibility = merge(center.signals(of: NSWorkspace.self, for: .didHideApplication), center.signals(of: NSWorkspace.self, for: .didUnhideApplication))
        let listings = merge(launches, visibility).map { _ -> DesktopEvent in
            let available = await RunningApplication.listed.compactMap { application -> SwitcherApplication? in
                let pid = application.processIdentifier
                return application.activationPolicy == .regular && pid != process
                    ? SwitcherApplication(
                        pid: pid, name: application.localizedName ?? "", bundleID: application.bundleIdentifier ?? "", isHidden: application.isHidden, launchDate: application.launchDate,
                        process: try? RunningApplication(application).process) : nil
            }.sorted { lhs, rhs in lhs.pid < rhs.pid }
            return .applicationsObserved(available)
        }
        return merge(listings, fronts)
    }

    func observationRecords(in state: DesktopState, pending: WorkspacePlacementPlan?) throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> {
        let process = ProcessInfo.processInfo.processIdentifier
        return try connection.windows(matching: state.settings.input.windows).filter { record in
            record.ownerPID != process && pending?.expectsWindow(bundleID: NSRunningApplication(processIdentifier: record.ownerPID)?.bundleIdentifier, pid: record.ownerPID) != false
        }
    }

    func observations(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState, pending: WorkspacePlacementPlan?) async -> [DesktopEvent] {
        async let observed = windowObservations(records, in: state, ranked: pending == nil)
        switch (pending, state.frontmostPID) {
        case (nil, let pid?):
            let focused = await readFocus(of: pid)
            let candidate = records.first { record in record.id == focused && record.ownerPID == pid }
            return await observed + [.focusObserved(candidate.map { WindowSnapshot.ID(rawValue: $0.id) })]
        case (nil, nil): return await observed + [.focusObserved(nil)]
        case (.some, _): return await observed
        }
    }

    func readFocus(of pid: pid_t) async -> CGWindowID? {
        do throws(WindowServerError) { return try await connection.focusedWindow(of: pid) } catch {
            logger.debug("Window focus read failed for pid \(pid): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func windowObservations(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState, ranked: Bool = false) async -> [DesktopEvent] {
        let owners = Set(records.map(\.ownerPID))
        let previous = state.windows.values.compactMap { window -> (CGWindowID, WindowIdentity)? in
            let id = window.id.rawValue
            return switch records[id: id] {
            case let record? where record.ownerConnectionID != nil && !window.matches(record): nil
            case nil where !owners.contains(window.pid): nil
            default: (id, window.identity)
            }
        }
        let (identities, failures) = await connection.identities(of: records, retaining: Dictionary(uniqueKeysWithValues: previous))
        failures.forEach { pid, failure in logger.debug("Window identity read failed for pid \(pid): \(String(describing: failure), privacy: .public)") }
        let observed = records.enumerated().compactMap { rank, record in snapshot(of: record, in: state, rank: ranked ? rank : nil, identity: identities[record.id]) }
        let peers = identities.keys.filter { records[id: $0] == nil }.sorted().compactMap { id -> WindowSnapshot? in
            switch (state.windows[.init(rawValue: id)], identities[id]) {
            case (let prior?, let identity?) where prior.process == nil || identity.process == nil || prior.process == identity.process:
                let refreshed = prior.with { window in
                    window.process = identity.process ?? prior.process
                    window.tabGroupID = identity.tabGroupID
                    window.documentURL = identity.documentURL
                    window.role = identity.role?.rawValue ?? prior.role
                    window.subrole = identity.subrole?.rawValue ?? prior.subrole
                    window.title = identity.title ?? prior.title
                }
                return refreshed != prior ? refreshed : nil
            default: return nil
            }
        }
        return observed.isEmpty && peers.isEmpty ? [] : [.windowsObserved(observed + peers)]
    }

    func snapshot(of record: WindowRecord, in state: DesktopState, rank: Int? = nil, identity: WindowIdentity? = nil) -> WindowSnapshot? {
        let application: (name: String?, bundleID: String?, isHidden: Bool) =
            switch state.applications.first(where: { listed in listed.pid == record.ownerPID && (identity?.process == nil || listed.process == identity?.process) && listed.process?.hasExited != true }
            ) {
            case let listed?: (listed.name, listed.bundleID, listed.isHidden)
            case nil:
                NSRunningApplication(processIdentifier: record.ownerPID).map { running in (running.localizedName ?? record.metadata?.ownerName, running.bundleIdentifier, running.isHidden) } ?? (
                    record.metadata?.ownerName, nil, false
                )
            }
        let filter = state.settings.input.windows
        let processName: String? =
            switch filter.excludedProcessNames.isEmpty {
            case true: nil
            case false: application.name ?? ServerConnection.processDisplayName(of: record.ownerPID)
            }
        let managed = record.ownerPID != ProcessInfo.processInfo.processIdentifier && filter.matches(record, processName: processName)
        let prior = state.previousWindow(for: record, known: identity)
        let isUnseen = prior == nil && record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: identity?.tabGroupID)
        return switch (managed, isUnseen) {
        case (true, false): state.display(for: record, preferring: prior?.displayID).map { display in WindowSnapshot(record, owned: application, known: identity, on: display, at: rank, in: state) }
        default: nil
        }
    }
}

// --- [SPACE_MEMBERSHIP]

extension DesktopState {
    func display(for record: WindowRecord, preferring prior: Display.ID? = nil) -> Display? {
        let usable = displays.filter(\.isUsable)
        let known = usable.filter { display in
            record.spaceIDs?.contains { space in activeSpaceByDisplay[display.uuid] == space || managedSurfaces.contains(ZoneSurfaceKey(displayUUID: display.uuid, spaceID: space)) } == true
        }
        let candidates =
            switch known.isEmpty {
            case true: usable
            case false: known
            }
        return candidates.display(holding: record.bounds, preferring: prior) ?? [prior, activeDisplayID].compactMap(\.self).lazy.compactMap { id in candidates[id: id] }.first ?? candidates.first
    }

    func space(of record: WindowRecord, on display: Display, preferring prior: SpaceRecord.ID?) -> SpaceRecord.ID? {
        let active = activeSpaceByDisplay[display.uuid]
        let known = (record.spaceIDs ?? []).filter { space in
            space != 0 && (space == active || record.isFullscreen == true || managedSurfaces.contains(ZoneSurfaceKey(displayUUID: display.uuid, spaceID: space)))
        }
        return [active, prior].compactMap(\.self).first(where: known.contains) ?? known.first
    }
}

// --- [WINDOW_SNAPSHOTS]

extension DesktopState {
    func previousWindow(for record: WindowRecord, known identity: WindowIdentity? = nil) -> WindowSnapshot? {
        windows[.init(rawValue: record.id)].flatMap { prior in
            let sameOwner = record.ownerConnectionID == nil ? prior.pid == record.ownerPID : prior.matches(record)
            return switch (sameOwner, prior.process, identity?.process) {
            case (true, let expected?, let current?): current == expected ? prior : nil
            case (true, let expected?, nil): expected.hasExited ? nil : prior
            case (true, nil, _): prior
            case (false, _, _): nil
            }
        }
    }
}

extension WindowSnapshot {
    init(
        _ record: WindowRecord, owned application: (name: String?, bundleID: String?, isHidden: Bool), known identity: WindowIdentity?, on display: Display, at rank: Int? = nil, in state: DesktopState
    ) {
        let id = ID(rawValue: record.id)
        let prior = state.previousWindow(for: record, known: identity)
        let tabGroupID = identity.map(\.tabGroupID) ?? prior?.tabGroupID
        let membership = state.space(of: record, on: display, preferring: prior?.spaceID)
        self.init(
            id: id, instance: prior?.instance ?? UUID(), pid: record.ownerPID, bundleID: application.bundleID ?? prior?.bundleID ?? "", appName: application.name ?? prior?.appName ?? "",
            title: identity?.title ?? record.title ?? prior?.title ?? "", frame: record.bounds, displayID: display.id,
            spaceID: membership ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0, nativeMembershipConfirmed: membership != nil, role: identity?.role?.rawValue ?? prior?.role,
            subrole: identity?.subrole?.rawValue ?? prior?.subrole, cornerRadii: record.cornerRadii ?? prior?.cornerRadii ?? state.policy.fallbackWindowCornerRadii,
            isMinimized: record.isMinimized ?? (!record.isOrderedIn && prior?.isMinimized == true),
            isHidden: application.isHidden || record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: tabGroupID) || record.isHidden ?? (!record.isOrderedIn && prior?.isHidden == true),
            isFullscreen: record.isFullscreen ?? prior?.isFullscreen ?? false, isSticky: record.isSticky ?? prior?.isSticky ?? false, opacity: record.alpha,
            mruRank: prior?.mruRank ?? rank ?? state.nextMRURank, stackingOrder: rank ?? prior?.stackingOrder ?? .max, creationRank: prior?.creationRank ?? state.nextCreationRank,
            tabGroupID: tabGroupID, process: identity?.process ?? prior?.process, ownerConnection: record.ownerConnectionID ?? prior?.ownerConnection,
            documentURL: identity.map(\.documentURL) ?? prior?.documentURL)
    }

    var asksBeforeOthers: Bool { role == NSAccessibility.Role.sheet.rawValue || [NSAccessibility.Subrole.dialog, .systemDialog].map(\.rawValue).contains(subrole) }

    fileprivate var identity: WindowIdentity {
        WindowIdentity(
            ownerPID: pid, process: process, title: title, role: role.map(NSAccessibility.Role.init(rawValue:)), subrole: subrole.map(NSAccessibility.Subrole.init(rawValue:)), tabGroupID: tabGroupID,
            documentURL: documentURL)
    }
}

// --- [POINTER_HIT_TESTING]

extension ServerConnection {
    func hoverCandidate(_ window: WindowSnapshot, from front: pid_t?) async -> WindowRecord? {
        switch pointerWindow(window) {
        case (let point, let target)? where await accessibilityWindow(at: point, of: target.ownerPID).map(target.sameOwner(as:)) == true:
            do throws(WindowServerError) {
                let focused: CGWindowID? =
                    switch front {
                    case let pid?: try await focusedWindow(of: pid)
                    case nil: nil
                    }
                switch focused {
                case nil: return target
                case let id?:
                    let active = try self.window(id: id, reading: [])
                    return switch (active?.ownerPID, active.flatMap(root(of:)), root(of: target)) {
                    case (let pid?, let frontRoot?, let hitRoot?) where pid == front && frontRoot != hitRoot: target
                    default: nil
                    }
                }
            } catch { return nil }
        default: return nil
        }
    }

    private func accessibilityWindow(at point: CGPoint, of pid: pid_t) async -> WindowRecord? {
        switch try? await accessibility.application(pid: pid).element(at: point) {
        case let element?: try? await window(for: element, reading: [])
        case nil: nil
        }
    }

    func pointerWindow(_ target: WindowSnapshot) -> (point: CGPoint, record: WindowRecord)? {
        switch (isPointerFree, CGEvent(source: nil)?.location) {
        case (true, let point?):
            hit(at: point).flatMap { hit in
                switch try? window(id: hit.id, reading: []) {
                case let window? where target.matches(window) && window.acceptsPointerInput && (hit.ownerConnection == 0 || hit.ownerConnection == window.ownerConnection): (point, window)
                default: nil
                }
            }
        default: nil
        }
    }

    private var isPointerFree: Bool {
        CGEventSource.flagsState(.hidSystemState).modifiers.isEmpty && ![CGMouseButton.left, .right, .center].contains { button in CGEventSource.buttonState(.hidSystemState, button: button) }
    }

    private func root(of window: WindowRecord) -> CGWindowID? {
        sequence(state: (next: Optional(window), visited: Set<CGWindowID>())) { ancestry -> WindowRecord? in
            switch ancestry.next {
            case let current? where current.hasParentInformation && ancestry.visited.insert(current.id).inserted:
                ancestry.next = current.parentID.flatMap { id in try? self.window(id: id, reading: []) }
                return current
            default: return nil
            }
        }.first { $0.parentID == nil }?.id
    }
}

// --- [WINDOW_VISIBILITY]

extension WindowRecord {
    var ownerConnectionID: Int32? {
        switch ownerConnection {
        case 0: nil
        case let id: id
        }
    }

    func isClosed(whileOwnerIsHidden isOwnerHidden: Bool, tabGroupID: String?) -> Bool { !isOrderedIn && isMinimized == false && !isOwnerHidden && tabGroupID == nil && spaceIDs?.isEmpty == true }

    func matches(visibleSpaces spaces: some Collection<Tagged<Space, UInt64>>) -> Bool {
        spaces.isEmpty || isSticky == true || (spaceIDs.map { own in own.contains(where: spaces.contains) } ?? isOrderedIn)
    }
}
