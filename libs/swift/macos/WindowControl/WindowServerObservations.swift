internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import Keyboard
internal import Tagged
internal import WindowServer
internal import os

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowServerSession {
    @MainActor static func workspaceEvents(excluding process: pid_t) -> some AsyncSequence<DesktopEvent, Never> & Sendable {
        func observe<Value: Sendable>(_ key: any KeyPath<NSWorkspace, Value> & Sendable, project: @escaping @Sendable (Value) -> DesktopEvent?) -> AsyncStream<DesktopEvent> {
            let (events, observed) = AsyncStream<DesktopEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observation = NSWorkspace.shared.observe(key, options: [.initial, .new]) { workspace, change in _ = project(change.newValue ?? workspace[keyPath: key]).map { observed.yield($0) } }
            observed.onTermination = { _ in observation.invalidate() }
            return events
        }
        let listed: @Sendable ([NSRunningApplication]) -> DesktopEvent = { running in
            let available = running.compactMap { application -> SwitcherApplication? in
                let pid = application.processIdentifier
                return application.activationPolicy == .regular && pid != process
                    ? SwitcherApplication(
                        pid: pid, name: application.localizedName ?? "", bundleID: application.bundleIdentifier ?? "", isHidden: application.isHidden, launchDate: application.launchDate) : nil
            }.sorted { lhs, rhs in lhs.pid < rhs.pid }
            return .applicationsObserved(available)
        }
        let frontmost = observe(\.frontmostApplication) { application in
            let pid = application?.processIdentifier
            return pid == process ? nil : .frontmostChanged(pid)
        }
        let center = NSWorkspace.shared.notificationCenter
        let visibility = merge(center.signals(of: NSWorkspace.self, for: .didHideApplication), center.signals(of: NSWorkspace.self, for: .didUnhideApplication))
        return merge(observe(\.runningApplications, project: listed), visibility.map { _ in listed(NSWorkspace.shared.runningApplications) }, frontmost)
    }

    func observations(in state: DesktopState, pending: WorkspacePlacementPlan? = nil) async -> [DesktopEvent] {
        let pid = state.frontmostPID
        let process = ProcessInfo.processInfo.processIdentifier
        switch try? connection.windows(matching: state.settings.input.windows) {
        case let rows?:
            let records = rows.filter { record in
                record.ownerPID != process && pending?.expectsWindow(bundleID: NSRunningApplication(processIdentifier: record.ownerPID)?.bundleIdentifier, pid: record.ownerPID) != false
            }
            async let observed = windowObservations(records, in: state, ranked: pending == nil)
            switch (pending, pid) {
            case (nil, let pid?):
                switch await focusCandidate(of: pid, visibleSpaces: Array(state.activeSpaceByDisplay.values), fallingBackTo: records) {
                case .success(let focused):
                    let candidate = focused.flatMap { id in records[id: id] }.flatMap { record in record.ownerPID == pid ? record : nil }
                    return await observed + [.focusObserved(candidate.map { WindowSnapshot.ID(rawValue: $0.id) })]
                case .failure: return await observed
                }
            case (nil, nil): return await observed + [.focusObserved(nil)]
            case (.some, _): return await observed
            }
        case nil: return []
        }
    }

    func focusCandidate(
        of pid: pid_t, visibleSpaces spaces: some Collection<Tagged<Space, UInt64>>, fallingBackTo records: @autoclosure () -> IdentifiedArrayOf<WindowRecord>?
    ) async -> Result<CGWindowID?, WindowServerError> {
        switch await Result(catching: { () async throws(WindowServerError) in try await connection.focusedWindow(of: pid) }) {
        case .success(let id): .success(id)
        case .failure(let failure) where failure.is(\.cancelled): .failure(failure)
        case .failure(let failure):
            switch records() {
            case let fallback?: .success(fallback.first { record in record.ownerPID == pid && record.tags.isDisjoint(with: [.minimized, .hidden]) && record.matches(visibleSpaces: spaces) }?.id)
            case nil: .failure(failure)
            }
        }
    }

    func windowObservations(_ id: CGWindowID, in state: DesktopState) async -> [DesktopEvent] {
        switch try? connection.window(id: id) {
        case let record?: await windowObservations([record], in: state)
        case nil: []
        }
    }

    func windowObservations(_ records: IdentifiedArrayOf<WindowRecord>, in state: DesktopState, ranked: Bool = false) async -> [DesktopEvent] {
        let (identities, failures) = await connection.identities(of: records, retaining: Dictionary(uniqueKeysWithValues: state.windows.map { id, window in (id.rawValue, window.identity) }))
        failures.forEach { pid, failure in logger.debug("Window identity read failed for pid \(pid): \(String(describing: failure), privacy: .public)") }
        let observed = records.enumerated().compactMap { rank, record in snapshot(of: record, in: state, rank: ranked ? rank : nil, identity: identities[record.id]) }
        let seen = Set(records.map(\.id))
        let peers = identities.keys.filter { !seen.contains($0) }.sorted().compactMap { id -> WindowSnapshot? in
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
            switch state.applications.first(where: { listed in listed.pid == record.ownerPID }) {
            case let listed?: (listed.name, listed.bundleID, listed.isHidden)
            case nil: NSRunningApplication(processIdentifier: record.ownerPID).map { running in (running.localizedName, running.bundleIdentifier, running.isHidden) } ?? (nil, nil, false)
            }
        let filter = state.settings.input.windows
        let processName = filter.excludedProcessNames.isEmpty ? nil : application.name ?? ServerConnection.processDisplayName(of: record.ownerPID)
        let managed = record.ownerPID != ProcessInfo.processInfo.processIdentifier && filter.matches(record, processName: processName)
        let display = managed ? state.displays.display(holding: record.bounds) ?? state.activeDisplay : nil
        let isUnseen = state.windows[.init(rawValue: record.id)] == nil && record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: identity?.tabGroupID)
        return (isUnseen ? nil : display).map { display in WindowSnapshot(record, owned: application, known: identity, on: display, at: rank, in: state) }
    }
}

extension WindowSnapshot {
    init(
        _ record: WindowRecord, owned application: (name: String?, bundleID: String?, isHidden: Bool), known identity: WindowIdentity?, on display: Display, at rank: Int? = nil, in state: DesktopState
    ) {
        let id = ID(rawValue: record.id)
        let prior = state.windows[id].flatMap { known in known.pid == record.ownerPID && (known.process == nil || identity?.process == nil || known.process == identity?.process) ? known : nil }
        let tabGroupID = identity.map(\.tabGroupID) ?? prior?.tabGroupID
        self.init(
            id: id, pid: record.ownerPID, bundleID: application.bundleID ?? prior?.bundleID ?? "", appName: application.name ?? prior?.appName ?? "",
            title: identity?.title ?? record.title ?? prior?.title ?? "", frame: record.bounds, displayID: display.id,
            spaceID: record.spaceIDs?.first ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0, nativeMembershipConfirmed: record.spaceIDs?.isEmpty == false,
            role: identity?.role?.rawValue ?? prior?.role, subrole: identity?.subrole?.rawValue ?? prior?.subrole,
            cornerRadii: record.cornerRadii ?? prior?.cornerRadii ?? state.policy.fallbackWindowCornerRadii, isMinimized: record.isMinimized ?? (!record.isOrderedIn && prior?.isMinimized == true),
            isHidden: application.isHidden || record.isClosed(whileOwnerIsHidden: application.isHidden, tabGroupID: tabGroupID) || record.isHidden ?? (!record.isOrderedIn && prior?.isHidden == true),
            isFullscreen: record.isFullscreen ?? prior?.isFullscreen ?? false, isSticky: record.isSticky ?? prior?.isSticky ?? false, opacity: record.alpha,
            mruRank: prior?.mruRank ?? rank ?? state.nextMRURank, stackingOrder: rank ?? prior?.stackingOrder ?? .max, creationRank: prior?.creationRank ?? state.nextCreationRank,
            tabGroupID: tabGroupID, process: identity?.process ?? prior?.process, documentURL: identity.map(\.documentURL) ?? prior?.documentURL)
    }

    var asksBeforeOthers: Bool { role == NSAccessibility.Role.sheet.rawValue || [NSAccessibility.Subrole.dialog, .systemDialog].map(\.rawValue).contains(subrole) }

    fileprivate var identity: WindowIdentity {
        WindowIdentity(
            ownerPID: pid, process: process, title: title, role: role.map(NSAccessibility.Role.init(rawValue:)), subrole: subrole.map(NSAccessibility.Subrole.init(rawValue:)), tabGroupID: tabGroupID,
            documentURL: documentURL)
    }
}

extension ServerConnection {
    func isReachedByPointer(_ id: CGWindowID, from front: pid_t?) async -> Bool {
        let pointer = CGEvent(source: nil)?.location
        let record = try? window(id: id, reading: [])
        let target = isPointerFree && pointer.flatMap(hit(at:))?.id == id ? record : nil
        switch target {
        case let target? where target.isOrderedIn:
            let focused: Result<CGWindowID?, WindowServerError> =
                switch front {
                case let pid?: await Result(catching: { () async throws(WindowServerError) in try await focusedWindow(of: pid) })
                case nil: .success(nil)
                }
            let isListed = await identities(of: [target]).identities[id] != nil
            return switch focused {
            case .success(let focused): isListed && isPointerFree && focused.map { focused in root(of: focused) != root(of: id) } ?? true
            case .failure: false
            }
        case .some, nil: return false
        }
    }

    private var isPointerFree: Bool {
        CGEventSource.flagsState(.hidSystemState).modifiers.isEmpty && ![CGMouseButton.left, .right, .center].contains { button in CGEventSource.buttonState(.hidSystemState, button: button) }
    }

    private func root(of id: CGWindowID) -> CGWindowID { sequence(first: id) { id in (try? self.window(id: id, reading: []))?.parentID }.prefix(8).reduce(id) { _, ancestor in ancestor } }
}

extension WindowRecord {
    func isClosed(whileOwnerIsHidden isOwnerHidden: Bool, tabGroupID: String?) -> Bool { !isOrderedIn && isMinimized == false && !isOwnerHidden && tabGroupID == nil }

    func matches(visibleSpaces spaces: some Collection<Tagged<Space, UInt64>>) -> Bool {
        let own = spaceIDs ?? []
        return spaces.isEmpty || own.isEmpty || own.contains(where: spaces.contains) || isSticky == true
    }
}
