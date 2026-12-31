internal import AccessibilityControl
internal import Algorithms
internal import AppKit
internal import ApplicationServices.HIServices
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
    private static let controls: Set<NSAccessibility.Role> = [.button, .radioButton, .checkBox, .popUpButton, .menuButton, .comboBox, .textArea, .textField, .slider, .link]
    private let client: AccessibilityClient
    private let deadline: ContinuousClock.Instant?
    private var ancestors: Set<Element> = []

    init(_ client: AccessibilityClient) {
        self.client = client
        let budget = client.policy.messagingTimeout
        deadline = budget > .zero ? client.currentInstant().advanced(by: budget) : nil
    }

    func remaining() throws(WindowServerError) -> Duration? {
        try WindowServerError.checkCancellation()
        return try deadline.map { limit throws(WindowServerError) in
            let remaining = client.currentInstant().duration(to: limit)
            try WindowServerError.require(remaining > .zero, .unanswered)
            return remaining
        }
    }

    mutating func resolve(_ element: Element, owner: ProcessInstance, window: WindowSnapshot?, isControl: Bool = false) async throws(WindowServerError) -> (hit: WindowController.Hit?, dockURL: URL?) {
        let role = ancestors.insert(element).inserted && element.applicationProcess == owner ? try await value(element.role) : .application
        switch (role, window) {
        case (.menuBar?, _), (.menuBarItem?, _): return (.menuBar, nil)
        case (.some(NSAccessibility.Role(rawValue: kAXDockItemRole)), _) where owner == Dock.process:
            let isApplication = try await value(element.subrole) == NSAccessibility.Subrole(rawValue: kAXApplicationDockItemSubrole)
            return (.dockItem(application: nil, windows: []), isApplication ? try await value(element.url) : nil)
        case (.window?, let window?) where isControl: return (.control(window), nil)
        case (.window?, let window?):
            let isTitle = try await value(element.titleUIElement).map(ancestors.contains) == true
            let isContent = isTitle ? false : try await value(element.contents)?.contains(where: ancestors.contains) == true
            return (isTitle ? .titleBar(window, application: try? RunningApplication(owner)) : isContent ? .content(window) : .window(window), nil)
        case (.window?, nil), (.application?, _): return (window.map(WindowController.Hit.window), nil)
        default:
            switch try await value(element.parent) {
            case let parent?: return try await resolve(parent, owner: owner, window: window, isControl: isControl || role.map(Self.controls.contains) == true)
            case nil: return (window.map(WindowController.Hit.window), nil)
            }
        }
    }

    private func value<Value, Access>(_ binding: Attribute<Value, Access>.Binding) async throws(WindowServerError) -> Value? {
        let timeout = try remaining()
        do throws(AccessibilityError) { return try await binding(priority: .high, timeout: timeout) } catch where error.isAbsent { return nil } catch { throw WindowServerError(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [APPLICATIONS]

extension WindowServerSession {
    @MainActor static func workspaceEvents(excluding process: pid_t) -> some AsyncSequence<DesktopEvent, Never> & Sendable {
        let fronts = RunningApplication.changes(of: .frontmost).compactMap { change -> DesktopEvent? in
            switch change {
            case .success(let current?) where current.process.pid == process: nil
            default: .frontmostChanged(change)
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
                    let focused = try await connection.focusedWindow(of: application.process.pid)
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
        var path = HitPath(connection.accessibility)
        let initial = try connection.window(at: point, reading: [])
        let selected = initial.flatMap(state.pointedWindow)
        let limit = try path.remaining()
        let element = try await WindowServerError.catching {
            let source = try selected?.process.map { process in try connection.accessibility.application(process) } ?? connection.accessibility.systemWide
            return try await source.withMessagingTimeout(limit).element(at: point, fallingBackToSystem: true, priority: .high)
        }
        let owner = element?.applicationProcess
        let result: (hit: WindowController.Hit?, dockURL: URL?)
        switch (element, owner) {
        case (let element?, let owner?) where selected == nil || selected?.process == owner:
            let parent = selected == nil ? nil : try await connection.window(for: element.withMessagingTimeout(path.remaining()), reading: [])
            let isContained = selected.map { row in parent.map(row.matches) == true } ?? true
            result = isContained ? try await path.resolve(element, owner: owner, window: selected) : (nil, nil)
        case (nil, _): result = (selected.map(WindowController.Hit.window), nil)
        case (_?, _): result = (nil, nil)
        }
        _ = try path.remaining()
        let confirmed = try connection.window(at: point, reading: [])
        let isUnmoved =
            initial.map { origin in confirmed.map { current in origin.ownerConnection != 0 && origin.sameOwner(as: current) && current.acceptsPointerInput && origin.bounds == current.bounds } == true
            } ?? (confirmed == nil)
        switch isUnmoved ? result.hit : nil {
        case nil: return nil
        case .dockItem? where initial != nil && initial?.ownerPID != owner?.pid: return nil
        case let hit?:
            try Self.confirm(selected, ownedBy: owner, in: confirmed)
            return switch result.dockURL {
            case let url?: try await dockItem(at: url, in: state)
            case nil: hit
            }
        }
    }

    private static func confirm(_ selected: WindowSnapshot?, ownedBy owner: ProcessInstance?, in record: WindowRecord?) throws(WindowServerError) {
        switch (selected, owner) {
        case (let window?, _): _ = try confirm(window, in: record)
        case (nil, let owner?): try WindowServerError.require(isLiving(owner), .noSuchProcess)
        case (nil, nil): ()
        }
    }

    private func dockItem(at url: URL, in state: DesktopState) async throws(WindowServerError) -> WindowController.Hit {
        let installation = url.isFileURL ? try? Installation(at: url) : nil
        let instances = try await WindowServerError.catching { try await installation?.runningInstances ?? [] }
        let application = instances.count == 1 ? instances.first.flatMap { application in application.process == Dock.process ? nil : application } : nil
        let windows = try application.map { application throws(WindowServerError) -> [WindowSnapshot] in
            let windows = try observationRecords(in: state, pending: nil).enumerated().compactMap { rank, record -> WindowSnapshot? in
                let member = state.windows[.init(rawValue: record.id)].flatMap { member in
                    member.process == application.process && member.hasIdentity && member.matches(record) && !state.isSetAside(member.id) && !member.isFullscreen
                        && !record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: member.tabGroupID) ? member : nil
                }
                return member?.with { window in (window.stackingOrder, window.isMinimized) = (rank, record.isMinimized ?? window.isMinimized) }
            }
            try WindowServerError.catching { try application.requireLive() }
            return windows
        }
        return .dockItem(application: application, windows: windows ?? [])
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
    ) throws(WindowServerError) -> (records: IdentifiedArrayOf<WindowRecord>, gone: [CGWindowID], isIncomplete: Bool) {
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
            return (confirmed, gone, (ids ?? requested).contains { id in confirmed[id: id] == nil })
        default: return (candidates, gone, ids?.contains { id in candidates[id: id] == nil } == true)
        }
    }

    func observations(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState) async -> [DesktopEvent] {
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

    func snapshots(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState, ranked: Bool = false) async -> [WindowSnapshot] {
        let owners = Set(records.lazy.map(\.ownerPID))
        let previous = state.windows.values.lazy.filter { window in
            records[id: window.id.rawValue].map { record in record.ownerConnectionID == nil || window.matches(record) } ?? owners.contains(window.pid)
        }
        let (identities, failures) = await connection.identities(of: records, retaining: Dictionary(uniqueKeysWithValues: previous.map { window in (window.id.rawValue, window.identity) }))
        failures.forEach { pid, failure in logger.debug("Window identity read failed for pid \(pid): \(String(describing: failure), privacy: .public)") }
        let observed = records.enumerated().compactMap { rank, record in snapshot(of: record, in: state, rank: ranked ? rank : nil, identity: identities[record.id]) }
        let peers = identities.lazy.filter { id, _ in records[id: id] == nil }.sorted { lhs, rhs in lhs.key < rhs.key }.compactMap { id, identity -> WindowSnapshot? in
            let prior = state.windows[.init(rawValue: id)].flatMap { prior in prior.process != nil && identity.process == prior.process ? prior : nil }
            let refreshed = prior?.with { window in
                (window.tabGroupID, window.documentURL, window.title) = (identity.tabGroupID, identity.documentURL, identity.title ?? window.title)
                (window.role, window.subrole) = (identity.role?.rawValue, identity.subrole?.rawValue)
            }
            return refreshed == prior && refreshed?.ruleTarget == prior?.ruleTarget ? nil : refreshed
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
        let name = filter.excludedProcessNames.isEmpty ? nil : application.name ?? ServerConnection.processDisplayName(of: record.ownerPID)
        let prior = state.previousWindow(for: record, known: identity)
        let isManaged =
            record.ownerPID != ProcessInfo.processInfo.processIdentifier && filter.matches(record, processName: name)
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

    var asksBeforeOthers: Bool { role == NSAccessibility.Role.sheet.rawValue || [NSAccessibility.Subrole.dialog, .systemDialog].map(\.rawValue).contains(subrole) }

    fileprivate var identity: WindowIdentity {
        WindowIdentity(
            ownerPID: pid, process: process, title: title, role: role.map(NSAccessibility.Role.init(rawValue:)), subrole: subrole.map(NSAccessibility.Subrole.init(rawValue:)), tabGroupID: tabGroupID,
            documentURL: documentURL)
    }
}

// --- [HOVER]

extension ServerConnection {
    func isHovering(_ window: WindowSnapshot, from front: pid_t?) async throws(WindowServerError) -> Bool {
        switch try pointed(at: window) {
        case (let point, let target)?:
            let located = try await accessibilityWindow(at: point, of: window)
            let focused = try await focusedRecord(of: front)
            let isDistinct = focused.map { focused in focused.ownerPID == front && root(of: focused).flatMap { origin in root(of: target).map { target in origin != target } } == true } ?? true
            let isTargeted = isDistinct && located.map(target.sameOwner(as:)) == true
            return try isTargeted ? pointed(at: window) != nil : false
        case nil: return false
        }
    }

    private func pointed(at window: WindowSnapshot) throws(WindowServerError) -> (point: CGPoint, record: WindowRecord)? {
        let isFree =
            CGEventSource.flagsState(.hidSystemState).modifiers.isEmpty && ![CGMouseButton.left, .right, .center].contains { button in CGEventSource.buttonState(.hidSystemState, button: button) }
        return try (isFree ? CGEvent(source: nil)?.location : nil).flatMap { point throws(WindowServerError) in
            try self.window(at: point, reading: []).flatMap { record throws(WindowServerError) in
                try record.acceptsPointerInput && window.matches(record) ? (point, WindowServerSession.confirm(window, in: record)) : nil
            }
        }
    }

    private func accessibilityWindow(at point: CGPoint, of target: WindowSnapshot) async throws(WindowServerError) -> WindowRecord? {
        let owner = try WindowServerError.require(target.process, or: .unanswered)
        let element = try await WindowServerError.catching { try await accessibility.application(owner).element(at: point, priority: .high) }
        switch element {
        case let element? where element.applicationProcess == owner: return try await window(for: element, reading: [])
        case .some, nil: return nil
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

    func isClosed(whileOwnerIsHidden isOwnerHidden: Bool, tabGroupID: String?) -> Bool { !isOrderedIn && isMinimized == false && !isOwnerHidden && tabGroupID == nil && spaceIDs?.isEmpty == true }

    func matches(visibleSpaces spaces: some Collection<Tagged<Space, UInt64>>) -> Bool {
        spaces.isEmpty || isSticky == true || (spaceIDs.map { own in own.contains(where: spaces.contains) } ?? isOrderedIn)
    }
}
