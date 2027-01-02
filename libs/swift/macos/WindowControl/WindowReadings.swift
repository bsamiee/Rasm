internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import Keyboard
internal import Processes
internal import Tagged
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

extension WindowSnapshot {
    struct Owner {
        let name: String?
        let bundleID: String?
        let isHidden: Bool
    }
}

private struct HitPath {
    let session: WindowServerSession
    let originPID: pid_t?
    let window: WindowSnapshot?

    func resolve(_ element: Element, owner: ProcessInstance, in state: DesktopState) async throws(WindowServerError) -> WindowController.Hit? {
        var ancestors: Set<Element> = [element]
        func ascend(_ element: Element, isControl: Bool) async throws(WindowServerError) -> WindowController.Hit? {
            let role = try await value(element.role)
            return switch (role, window) {
            case (.menuBar?, _), (.menuBarItem?, _): .menuBar
            case (.dockItem?, _) where owner == Dock.process: try await originPID == nil || originPID == owner.pid ? dockItem(element, owner: owner, in: state) : nil
            case (.window?, let window?) where isControl: .control(window)
            case (.window?, let window?) where try await value(element.titleUIElement).map(ancestors.contains) == true: .titleBar(window, application: try? RunningApplication(owner))
            case (.window?, let window?) where try await value(element.contents)?.contains(where: ancestors.contains) == true: .content(window)
            case (.window?, _), (.application?, _): window.map(WindowController.Hit.window)
            case (_, _):
                switch try await value(element.parent) {
                case let parent? where parent.applicationProcess == owner && ancestors.insert(parent).inserted:
                    try await ascend(parent, isControl: isControl || role.map(session.controlRoles.contains) == true)
                case .some, nil: window.map(WindowController.Hit.window)
                }
            }
        }
        return try await ascend(element, isControl: false)
    }

    private func value<Value: Sendable>(_ accessor: Attribute<Value>.Accessor) async throws(WindowServerError) -> Value? {
        do throws(AccessibilityError) { return try await accessor() } catch where error.isAbsent { return nil } catch { throw WindowServerError(error) }
    }

    private func dockItem(_ element: Element, owner: ProcessInstance, in state: DesktopState) async throws(WindowServerError) -> WindowController.Hit {
        let url = try await value(element.subrole) == .applicationDockItem ? value(element.url) : nil
        let deadline = try session.connection.accessibility.remaining().map { ContinuousClock.now.advanced(by: $0) }
        let selection = await Result { () async throws(ApplicationError) -> RunningApplication? in
            switch url {
            case let url? where url.isFileURL:
                let instances = try await Installation.read(at: url).runningInstances(by: deadline)
                return instances.count == 1 ? instances.first : nil
            case .some, nil: return nil
            }
        }
        switch selection {
        case .success(let application?) where application.process != owner:
            let windows = try session.observationRecords(in: state, pending: nil).enumerated().compactMap { rank, record -> WindowSnapshot? in
                let id = WindowSnapshot.ID(rawValue: record.id)
                return state.windows[id].flatMap { member in
                    member.process == application.process && member.hasIdentity && member.matches(record) && !state.isSetAside(member.id) && !member.isFullscreen
                        && !record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: member.tabGroupID)
                        ? member.with { window in (window.stackingOrder, window.isMinimized) = (rank, record.isMinimized ?? window.isMinimized) } : nil
                }
            }
            try WindowServerError.catching { try application.requireLive() }
            return .dockItem(application: application, windows: windows)
        case .success, .failure(.absent), .failure(.notRunning): return .dockItem(application: nil, windows: [])
        case .failure(.cancelled): throw .cancelled
        case .failure(.deadlineExpired): throw .unanswered
        case .failure(let error): throw WindowServerError(error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccessibilityClient {
    fileprivate func observing<Value, Failure: Error>(_ operation: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let timeout = policy.messagingTimeout
        return try await timeout > .zero ? withDeadline(in: timeout, operation) : operation()
    }

    fileprivate func remaining() throws(WindowServerError) -> Duration? {
        try WindowServerError.checkCancellation()
        return try ProcessRequests.deadline.map { limit throws(WindowServerError) in
            let remaining = currentInstant().duration(to: limit)
            try WindowServerError.require(remaining > .zero, .unanswered)
            return remaining
        }
    }
}

// --- [APPLICATIONS]

extension WindowServerSession {
    @MainActor static func workspaceEvents(excluding process: pid_t) -> some AsyncSequence<DesktopEvent, Never> & Sendable {
        let fronts = RunningApplication.changes(of: .frontmost).compactMap { change -> DesktopEvent? in
            switch change {
            case .success(let current?) where current.process.pid == process: nil
            case .success, .failure: .frontmostChanged(change)
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        let visibility = merge(center.signals(of: NSWorkspace.self, for: .didHideApplication), center.signals(of: NSWorkspace.self, for: .didUnhideApplication))
        let listings = merge(RunningApplication.listingChanges(), visibility).map { _ -> DesktopEvent in
            let listed = await RunningApplication.listed.filter { application in application.activationPolicy == .regular && application.processIdentifier != process }
            return .applicationsObserved(
                listed.map { application in
                    SwitcherApplication(
                        pid: application.processIdentifier, name: application.localizedName ?? "", bundleID: application.bundleIdentifier ?? "", isHidden: application.isHidden,
                        launchDate: application.launchDate, running: try? RunningApplication(application))
                }.sorted(using: KeyPathComparator(\.pid)))
        }
        return merge(listings, fronts)
    }

    func readFocus(of application: RunningApplication?) async -> Result<CGWindowID?, WindowControlError> {
        switch application {
        case nil: .success(nil)
        case let application?:
            await Result { () async throws(WindowControlError) in
                try await WindowControlError.catching {
                    try application.requireLive()
                    let focused = try await connection.accessibility.observing { () async throws(WindowServerError) in try await connection.focusedWindow(of: application.process.pid) }
                    try application.requireLive()
                    return focused
                }
            }
        }
    }
}

// --- [HITS]

extension WindowServerSession {
    func hit(at point: CGPoint, in state: DesktopState) async throws(WindowServerError) -> WindowController.Hit? {
        let client = connection.accessibility
        return try await client.observing { () async throws(WindowServerError) in
            let initial = try connection.window(at: point, reading: [])
            let selected = initial.flatMap(state.pointedWindow)
            let element = try await WindowServerError.catching {
                let source = try selected?.process.map { process in try client.application(process) } ?? client.systemWide
                return try await source.requesting(priority: .high).hitTest(at: point, scope: .targetThenSystemWide)?.element
            }
            let owner = element?.applicationProcess
            let target: WindowController.Hit? =
                switch (element, owner, selected) {
                case (nil, _, _): selected.map(WindowController.Hit.window)
                case (_, nil, _): nil
                case (_, let owner?, let window?) where window.process != owner: nil
                case (let element?, _, let window?) where try await connection.window(for: element, reading: []).map(window.matches) != true: nil
                case (let element?, let owner?, _): try await HitPath(session: self, originPID: initial?.ownerPID, window: selected).resolve(element, owner: owner, in: state)
                }
            _ = try client.remaining()
            return try target.flatMap { hit throws(WindowServerError) in
                let confirmed = try connection.window(at: point, reading: [])
                let isUnmoved =
                    switch (initial, confirmed) {
                    case (let origin?, let current?): origin.ownerConnection != 0 && origin.sameOwner(as: current) && current.acceptsPointerInput && origin.bounds == current.bounds
                    case (nil, nil): true
                    case (_, _): false
                    }
                switch selected {
                case _ where !isUnmoved: return nil
                case let window?: _ = try Self.confirm(window, in: confirmed)
                case nil: try WindowServerError.require(Self.isLiving(owner), .noSuchProcess)
                }
                return hit
            }
        }
    }
}

// --- [WINDOW_LISTS]

extension WindowServerSession {
    func observationRecords(in state: DesktopState, pending: WorkspacePlacementPlan?) throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> {
        let process = ProcessInfo.processInfo.processIdentifier
        let expected = pending?.expected
        return try connection.windows(matching: state.settings.input.windows).filter { record in
            record.ownerPID != process
                && (expected.map { expected in
                    expected.pids.contains(record.ownerPID) || NSRunningApplication(processIdentifier: record.ownerPID)?.bundleIdentifier.map(expected.bundleIDs.contains) == true
                } ?? true)
        }
    }

    func watched(
        _ ids: [CGWindowID]?, in state: DesktopState, reading fields: WindowRecord.Fields, pending: WorkspacePlacementPlan?, events: ServerConnection.Notifications?
    ) throws(WindowServerError) -> (records: IdentifiedArrayOf<WindowRecord>, gone: [CGWindowID], unread: [CGWindowID]) {
        let subscribed = events?.watchedWindows
        let candidates =
            switch ids {
            case let ids?: try connection.windows(.ids(ids), reading: fields)
            case nil: try observationRecords(in: state, pending: pending)
            }
        let full = ids == nil && pending == nil
        let covered = subscribed?.isSuperset(of: candidates.ids) == true && events?.watchedWindows?.isSuperset(of: candidates.ids) == true
        let expanding = !covered && events != nil && !candidates.isEmpty
        let managed = full || expanding ? Set(state.windows.keys.lazy.map(\.rawValue)) : []
        let unlisted = full ? managed.subtracting(candidates.ids).sorted() : []
        let listed: IdentifiedArrayOf<WindowRecord> = unlisted.isEmpty ? [] : try connection.windows(.ids(unlisted), reading: [])
        let gone = unlisted.filter { id in listed[id: id].flatMap { record in state.previousWindow(for: record) } == nil }
        switch events {
        case let events? where expanding:
            try events.watch(managed.union(candidates.ids))
            let requested = Array(candidates.ids)
            let current = try connection.windows(.ids(requested), reading: fields)
            let confirmed = IdentifiedArray(
                uniqueElements: candidates.compactMap { candidate in current[id: candidate.id].flatMap { row in candidate.ownerConnection != 0 && candidate.sameOwner(as: row) ? row : nil } })
            return (confirmed, gone, (ids ?? requested).filter { id in confirmed[id: id] == nil })
        case .some, nil: return (candidates, gone, ids?.filter { id in candidates[id: id] == nil } ?? [])
        }
    }

    func observations(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState) async -> [DesktopEvent] {
        await connection.accessibility.observing {
            async let observed = snapshots(records, in: state, ranked: true)
            let application = state.focusFailure == nil ? state.frontmost : nil
            async let reading = readFocus(of: application)
            let (rows, focus) = await (observed, reading)
            let result = focus.flatMap { number -> Result<WindowSnapshot.ID?, WindowControlError> in
                let row = number.flatMap { number in rows.first { row in row.id.rawValue == number } }
                let isKnown = row.map { row in row.process == application?.process && records[id: row.id.rawValue].map(row.matches) == true } ?? (number == nil)
                return isKnown ? .success(row?.id) : .failure(.windowServer(.unanswered))
            }
            return rows.events + [.focusObserved(state.focusFailure.map(Result.failure) ?? result)]
        }
    }

    func snapshots(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState, ranked: Bool = false) async -> [WindowSnapshot] {
        let owners = Set(records.lazy.map(\.ownerPID))
        let previous = state.windows.values.lazy.filter { window in
            records[id: window.id.rawValue].map { record in record.ownerConnectionID == nil || window.matches(record) } ?? owners.contains(window.pid)
        }
        let (identities, failures) = await connection.accessibility.observing {
            await connection.identities(of: records, retaining: Dictionary(uniqueKeysWithValues: previous.map { window in (window.id.rawValue, window.identity) }))
        }
        failures.forEach { pid, failure in logger.debug("Window identity read failed for pid \(pid): \(String(describing: failure), privacy: .public)") }
        let observed = records.enumerated().compactMap { rank, record in snapshot(of: record, in: state, rank: ranked ? rank : nil, identity: identities[record.id]) }
        let unlisted = identities.lazy.filter { id, _ in records[id: id] == nil }
        let peers = unlisted.sorted { lhs, rhs in lhs.key < rhs.key }.compactMap { id, identity -> WindowSnapshot? in
            let key = WindowSnapshot.ID(rawValue: id)
            switch state.windows[key] {
            case let prior? where prior.process != nil && identity.process == prior.process:
                var updated = prior
                updated.tabGroupID = identity.tabGroupID
                updated.documentURL = identity.documentURL
                updated.title = identity.title ?? prior.title
                updated.role = identity.role?.rawValue
                updated.subrole = identity.subrole?.rawValue
                return updated == prior ? nil : updated
            case .some, nil: return nil
            }
        }
        return observed + peers
    }

    func snapshot(of record: WindowRecord, in state: DesktopState, rank: Int? = nil, identity: WindowIdentity? = nil) -> WindowSnapshot? {
        let listed = state.applications.first { listed in listed.pid == record.ownerPID && (identity?.process == nil || listed.process == identity?.process) && listed.process?.hasExited != true }
        let running = listed == nil ? NSRunningApplication(processIdentifier: record.ownerPID) : nil
        let application = WindowSnapshot.Owner(
            name: listed?.name ?? running?.localizedName ?? record.metadata?.ownerName, bundleID: listed?.bundleID ?? running?.bundleIdentifier,
            isHidden: listed?.isHidden ?? running?.isHidden ?? false)
        let filter = state.settings.input.windows
        let name = filter.excludedProcessNames.isEmpty ? nil : application.name ?? (try? ServerConnection.processDisplayName(of: record.ownerPID))
        let prior = state.previousWindow(for: record, known: identity)
        let isManaged =
            record.ownerPID != ProcessInfo.processInfo.processIdentifier && filter.matches(record, processName: name, bundleIdentifier: application.bundleID)
            && (prior != nil || !record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: identity?.tabGroupID))
        return (isManaged ? state.display(for: record, preferring: prior?.displayID) : nil).map { display in
            WindowSnapshot(record, owned: application, known: identity, on: display, at: rank, in: state, prior: prior)
        }
    }
}

// --- [WINDOW_SNAPSHOTS]

extension [WindowSnapshot] { var events: [DesktopEvent] { isEmpty ? [] : [.windowsObserved(self)] } }

extension DesktopState {
    func pointedWindow(_ record: WindowRecord) -> WindowSnapshot? {
        let selected = record.acceptsPointerInput ? windows[.init(rawValue: record.id)] : nil
        return selected.flatMap { window in window.matches(record) ? projectedTarget(window) : nil }
    }

    func projectedTarget(_ window: WindowSnapshot) -> WindowSnapshot? { window.hasIdentity && !isSetAside(window.id) && isProjectedVisible(window) ? window : nil }

    func display(for record: WindowRecord, preferring prior: Display.ID? = nil) -> Display? {
        let usable = displays.lazy.filter(\.isUsable)
        let known = usable.filter { display in record.spaceIDs?.contains { space in isManaged(space, on: display) } == true }
        let candidates = known.isEmpty ? usable : known
        return candidates.display(holding: record.bounds, preferring: prior) ?? prior.flatMap { id in candidates[id: id] } ?? activeDisplayID.flatMap { id in candidates[id: id] } ?? candidates.first
    }

    func space(of record: WindowRecord, on display: Display, preferring prior: SpaceRecord.ID?) -> SpaceRecord.ID? {
        let known = (record.spaceIDs ?? []).lazy.filter { space in space != 0 && (record.isFullscreen == true || isManaged(space, on: display)) }
        return [activeSpaceByDisplay[display.uuid], prior].lazy.compactMap(\.self).first(where: known.contains) ?? known.first
    }

    func previousWindow(for record: WindowRecord, known identity: WindowIdentity? = nil) -> WindowSnapshot? {
        windows[.init(rawValue: record.id)].flatMap { prior in
            let isSameOwner = record.ownerConnectionID == nil ? prior.pid == record.ownerPID : prior.matches(record)
            let isSameProcess = prior.process.map { expected in identity?.process.map { current in current == expected } ?? !expected.hasExited } ?? true
            return isSameOwner && isSameProcess ? prior : nil
        }
    }

    private func isManaged(_ space: SpaceRecord.ID, on display: Display) -> Bool {
        activeSpaceByDisplay[display.uuid] == space || managedSurfaces.contains(ZoneSurfaceKey(displayUUID: display.uuid, spaceID: space))
    }
}

extension WindowSnapshot {
    init(_ record: WindowRecord, owned application: Owner, known identity: WindowIdentity?, on display: Display, at rank: Int? = nil, in state: DesktopState, prior: WindowSnapshot?) {
        let tabGroupID = identity.map(\.tabGroupID) ?? prior?.tabGroupID
        let membership = state.space(of: record, on: display, preferring: prior?.spaceID)
        self.init(
            id: ID(rawValue: record.id), instance: prior?.instance ?? UUID(), pid: record.ownerPID, bundleID: application.bundleID ?? prior?.bundleID ?? "",
            appName: application.name ?? prior?.appName ?? "", title: identity?.title ?? record.title ?? prior?.title ?? "", frame: record.bounds, displayID: display.id,
            spaceID: membership ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0, nativeMembershipConfirmed: membership != nil,
            role: identity.map { $0.role?.rawValue } ?? prior?.role, subrole: identity.map { $0.subrole?.rawValue } ?? prior?.subrole,
            cornerRadii: record.cornerRadii ?? prior?.cornerRadii ?? state.policy.fallbackWindowCornerRadii, isMinimized: record.isMinimized ?? (!record.isOrderedIn && prior?.isMinimized == true),
            isHidden: application.isHidden || record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: tabGroupID) || record.isHidden ?? (!record.isOrderedIn && prior?.isHidden == true),
            isFullscreen: record.isFullscreen ?? prior?.isFullscreen ?? false, isSticky: record.isSticky ?? prior?.isSticky ?? false, opacity: record.alpha,
            mruRank: prior?.mruRank ?? rank ?? state.nextMRURank, stackingOrder: rank ?? prior?.stackingOrder ?? .max, creationRank: prior?.creationRank ?? state.nextCreationRank,
            tabGroupID: tabGroupID, process: identity?.process ?? prior?.process, ownerConnection: record.ownerConnectionID ?? prior?.ownerConnection,
            documentURL: identity.map(\.documentURL) ?? prior?.documentURL)
    }

    var asksBeforeOthers: Bool { role == NSAccessibility.Role.sheet.rawValue || subrole == NSAccessibility.Subrole.dialog.rawValue || subrole == NSAccessibility.Subrole.systemDialog.rawValue }

    fileprivate var identity: WindowIdentity {
        WindowIdentity(
            ownerPID: pid, process: process, title: title, role: role.map(NSAccessibility.Role.init(rawValue:)), subrole: subrole.map(NSAccessibility.Subrole.init(rawValue:)), tabGroupID: tabGroupID,
            documentURL: documentURL)
    }
}

// --- [HOVER]

extension ServerConnection {
    func isHovering(_ window: WindowSnapshot, from front: pid_t?) async throws(WindowServerError) -> Bool {
        try await accessibility.observing { () async throws(WindowServerError) in
            switch try pointed(at: window) {
            case (let point, let target)? where try await accessibilityWindow(at: point, of: window).map(target.sameOwner(as:)) == true:
                let focused = try await focusedRecord(of: front)
                let isDistinct = focused.map { focused in focused.ownerPID == front && root(of: focused).flatMap { origin in root(of: target).map { target in origin != target } } == true } ?? true
                _ = try accessibility.remaining()
                return try isDistinct ? pointed(at: window) != nil : false
            case .some, nil: return false
            }
        }
    }

    private func pointed(at window: WindowSnapshot) throws(WindowServerError) -> (point: CGPoint, record: WindowRecord)? {
        let isFree = CGEventSource.flagsState(.hidSystemState).modifiers.isEmpty && NSEvent.pressedMouseButtons == 0
        return try (isFree ? CGEvent(source: nil)?.location : nil).flatMap { point throws(WindowServerError) in
            try self.window(at: point, reading: []).flatMap { record throws(WindowServerError) in
                try record.acceptsPointerInput && window.matches(record) ? (point, WindowServerSession.confirm(window, in: record)) : nil
            }
        }
    }

    private func accessibilityWindow(at point: CGPoint, of target: WindowSnapshot) async throws(WindowServerError) -> WindowRecord? {
        let owner = try WindowServerError.require(target.process, or: .unanswered)
        let element = try await WindowServerError.catching { try await accessibility.application(owner).requesting(priority: .high).hitTest(at: point)?.element }
        return switch element {
        case let element? where element.applicationProcess == owner: try await window(for: element, reading: [])
        case .some, nil: nil
        }
    }

    private func focusedRecord(of front: pid_t?) async throws(WindowServerError) -> WindowRecord? {
        switch front {
        case let front?: try await focusedWindow(of: front).map { id throws(WindowServerError) in try WindowServerError.require(window(id: id, reading: []), or: .absent) }
        case nil: nil
        }
    }

    private func root(of record: WindowRecord) -> CGWindowID? {
        sequence(state: (next: Optional(record), visited: Set<CGWindowID>())) { ancestry -> WindowRecord? in
            let current = ancestry.next.flatMap { window in window.hasParentInformation && ancestry.visited.insert(window.id).inserted ? window : nil }
            ancestry.next = current?.parentID.flatMap { id in try? self.window(id: id, reading: []) }
            return current
        }.first { window in window.parentID == nil }?.id
    }
}

// --- [WINDOW_VISIBILITY]

extension WindowRecord {
    var ownerConnectionID: Int32? { ownerConnection == 0 ? nil : ownerConnection }

    func isClosed(whileOwnerIsHidden isOwnerHidden: Bool, tabGroupID: WindowIdentity.TabGroupID?) -> Bool {
        let absent = !isOrderedIn && spaceIDs?.isEmpty == true
        let hidden = isOwnerHidden || isMinimized != false || tabGroupID != nil
        return absent && !hidden
    }

    func matches(visibleSpaces spaces: some Collection<Tagged<Space, UInt64>>) -> Bool {
        spaces.isEmpty || isSticky == true || (spaceIDs.map { own in own.contains(where: spaces.contains) } ?? isOrderedIn)
    }
}
