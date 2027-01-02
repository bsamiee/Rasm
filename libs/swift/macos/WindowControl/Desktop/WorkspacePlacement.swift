internal import Algorithms
public import CasePaths
internal import Containers
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup @TaggedCodable public enum WorkspaceLaunchTarget: Hashable, Sendable {
    case appBundle(bundleID: String)
    case file(url: URL)
    case url(url: URL)
    case executable(url: URL, arguments: [String])
}

@MemberwiseInit(.public) public struct WorkspaceAppSnapshot: Hashable, Codable, Sendable {
    public let bundleID: String
    @Init(.public) public internal(set) var displayUUID: UUID?
    public let normalizedFrame: CGRect
    public var zoneIndices: [Int] = []
    public var launchTarget: WorkspaceLaunchTarget? = nil
    public var windowTitle: String? = nil
    public var documentURL: URL? = nil
}

@MemberwiseInit(.public) public struct WorkspaceLayoutSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UUID>
    public let name: String
    public let displays: [Display]
    public let apps: [WorkspaceAppSnapshot]

    var persistable: Self { excludingDisplays(Set(displays.lazy.filter { $0.configuration.registeredUUID == nil }.map(\.uuid))) }

    func excludingDisplays(_ ids: Set<UUID>) -> Self {
        Self(
            id: id, name: name, displays: displays.filter { display in !ids.contains(display.uuid) },
            apps: apps.map { app in
                var kept = app
                kept.displayUUID = app.displayUUID.flatMap { display in ids.contains(display) ? nil : display }
                return kept
            })
    }
}

@MemberwiseInit(.fileprivate) public struct WorkspacePlacementProgress: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let layoutID: WorkspaceLayoutSnapshot.ID
    public let total: Int
    public let placed: Int
    public let failed: Int
    public let expired: Int
    public let supersededBy: UInt64?

    public var superseded: Int { supersededBy == nil ? 0 : total - placed - failed }
    public var pending: Int { total - placed - failed - superseded }
}

struct WorkspacePlacementPlan: Equatable, Sendable {
    fileprivate struct Launch: Hashable, Sendable {
        let target: WorkspaceLaunchTarget
        let bundleID: String
    }

    fileprivate struct Match {
        enum Evidence: Comparable {
            case bundle
            case title
            case document
            case documentAndTitle
        }

        let index: Int
        let windowID: WindowSnapshot.ID
        let evidence: Evidence
    }

    struct Write: Equatable, Sendable {
        let revision: UInt64
        let index: Int
        let request: FrameWriteRequest
        let window: WindowSnapshot
        let source: Display?
        let destination: Display
    }

    @CasePathable @dynamicMemberLookup fileprivate enum Phase: Equatable, Sendable {
        case resolving
        case launching(Launch)
        case waiting(ProcessInstance)
        case writing
        case placed
        case failed
        case expired

        var pending: Bool { ![.placed, .failed, .expired].contains(self) }
    }

    let revision: UInt64
    var layout: WorkspaceLayoutSnapshot
    let firstArrivalRank: Int
    fileprivate var phases: [Phase]
    var usedWindows: [WindowSnapshot.ID: Int] = [:]
    var writes: [CGWindowID: Write] = [:]

    var hasPending: Bool { phases.contains(where: \.pending) }
    var progress: WorkspacePlacementProgress { summarize(supersededBy: nil) }
    var expired: Self {
        var plan = self
        plan.phases = phases.map { $0.pending ? .expired : $0 }
        plan.writes.removeAll()
        return plan
    }

    fileprivate func settling(_ write: Write, as phase: Phase) -> Self {
        var plan = self
        plan.writes[write.request.windowID] = nil
        plan.phases[write.index] = phase
        return plan
    }

    var expected: (bundleIDs: Set<String>, pids: Set<pid_t>) {
        (Set(zip(phases, layout.apps).lazy.filter { phase, _ in phase == .resolving }.map(\.1.bundleID)), Set(phases.lazy.compactMap(\.waiting?.pid)))
    }

    private func candidates(in windows: [WindowSnapshot]) -> [Match] {
        let inventory = windows.compactMap { window in usedWindows[window.id] == window.creationRank ? nil : (window: window, document: window.documentURL?.standardized) }
        let byBundle = inventory.grouped(by: \.window.bundleID)
        let byOwner = inventory.grouped(by: \.window.process)
        return phases.indices.flatMap { index -> [Match] in
            let app = layout.apps[index]
            let phase = phases[index]
            let eligible: [(window: WindowSnapshot, document: URL?)] =
                switch phase {
                case .resolving: byBundle[app.bundleID, default: []]
                case .waiting(let owner): byOwner[owner, default: []]
                case .launching, .writing, .placed, .failed, .expired: []
                }
            let document = app.documentURL?.standardized
            return eligible.compactMap { window, observed in
                let evidence: Match.Evidence? =
                    switch (document, app.windowTitle) {
                    case (let requested?, let title) where observed == requested: title == window.title ? .documentAndTitle : .document
                    case (.some, _): nil
                    case (nil, let title?): window.title == title ? .title : nil
                    case (nil, nil): phase == .resolving || window.creationRank >= firstArrivalRank ? .bundle : nil
                    }
                return evidence.map { Match(index: index, windowID: window.id, evidence: $0) }
            }
        }
    }

    fileprivate func resolve(in windows: [WindowSnapshot], launchingMissing: Bool) -> (matches: [Match], launches: [(Int, Launch)]) {
        let candidates = candidates(in: windows)
        let rounds = sequence(state: candidates) { remaining -> Dictionary<Int, Match>.Values? in
            let byWindow = remaining.grouped(by: \.windowID).compactMapValues(Self.strongest)
            let unique = remaining.grouped(by: \.index).compactMapValues(Self.strongest).filter { index, match in byWindow[match.windowID]?.index == index }
            return unique.first.map { _ in
                let occupied = Set(unique.values.lazy.map(\.windowID))
                remaining.removeAll { match in occupied.contains(match.windowID) || unique[match.index] != nil }
                return unique.values
            }
        }
        let matches = rounds.joined().keyed(by: \.index)
        let ordered = phases.indices.compactMap { index in matches[index] }
        let assigned = Set(ordered.lazy.map(\.windowID))
        let available = Set(candidates.lazy.filter { match in !assigned.contains(match.windowID) }.map(\.index))
        let missing = phases.indices.filter { index in launchingMissing && phases[index] == .resolving && matches[index] == nil && !available.contains(index) }
        return (
            ordered,
            missing.map { index in
                let app = layout.apps[index]
                return (index, Launch(target: app.launchTarget ?? .appBundle(bundleID: app.bundleID), bundleID: app.bundleID))
            }
        )
    }

    private static func strongest(_ candidates: [Match]) -> Match? {
        let best = candidates.max { lhs, rhs in lhs.evidence < rhs.evidence }
        return best.flatMap { match in candidates.lazy.filter { $0.evidence == match.evidence }.dropFirst().first == nil ? match : nil }
    }

    fileprivate func summarize(supersededBy revision: UInt64?) -> WorkspacePlacementProgress {
        func count(_ settled: Phase) -> Int { phases.count(where: { phase in phase == settled }) }
        let expired = count(.expired)
        return WorkspacePlacementProgress(
            revision: self.revision, layoutID: layout.id, total: phases.count, placed: count(.placed), failed: count(.failed) + expired, expired: expired, supersededBy: revision)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [LAYOUTS]

    func workspaceLayout(named name: String) -> WorkspaceLayoutSnapshot? {
        workspaceLayouts.values.filter { layout in layout.name.caseInsensitiveCompare(name) == .orderedSame }.min { lhs, rhs in lhs.id < rhs.id }
    }

    mutating func saveWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot, captured: Bool = false) -> [DesktopEffect] {
        workspaceLayouts[layout.id] = layout
        let saved = DesktopEffect.persistWorkspaceLayout(layout)
        return captured ? [saved, .showNotice(title: layout.name, subtitle: String(localized: "Captured \(layout.apps.count) windows", bundle: .module), displayID: activeDisplayID)] : [saved]
    }

    mutating func finishWorkspaceCapture(_ opening: UUID, saving layout: WorkspaceLayoutSnapshot?) -> [DesktopEffect] {
        let isOpen = interactionMode[case: \.capturingWorkspace]?.opening == opening
        interactionMode = isOpen ? .idle : interactionMode
        return (isOpen ? layout : nil).map { layout in saveWorkspaceLayout(layout, captured: true) } ?? []
    }

    mutating func beginWorkspaceCapture(named name: String, id: WorkspaceLayoutSnapshot.ID, of scope: WorkspaceCaptureScope) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        interactionMode = .capturingWorkspace(captureModel(named: name, id: id, of: scope))
        return teardown
    }

    private func isCaptured(_ window: WindowSnapshot, by scope: WorkspaceCaptureScope) -> Bool {
        switch scope {
        case .all: true
        case .display(let uuid): display(for: window)?.uuid == uuid
        case .space(let id): window.spaceID == id
        case .activeSpace: window.spaceID == activeSpaceID
        case .application(let bundleID): window.bundleID == bundleID
        case .windows(let ids): ids.contains(window.id)
        }
    }

    func captureModel(named name: String, id: WorkspaceLayoutSnapshot.ID, of scope: WorkspaceCaptureScope = .all) -> DesktopCaptureEditorModel<WindowSnapshot.ID> {
        let located = projectedWindows { window in isCaptured(window, by: scope) }.compactMap { window in
            display(for: window).map { display in (window: window, display: display, surface: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)) }
        }
        let layouts = located.keyed(by: \.surface).compactMapValues { item in zones.layout(for: item.surface)?.resolved(in: item.display.usableBounds) }
        let windows = located.map { window, display, surface in
            DesktopCaptureCandidate(
                id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, display: display,
                launchTarget: window.documentURL.map { url in url.isFileURL ? .file(url: url) : .url(url: url) } ?? .appBundle(bundleID: window.bundleID),
                zones: layouts[surface].map { zoneIndices(covering: window, on: surface, in: $0) } ?? [], documentURL: window.documentURL, instance: window.instance, isMinimized: window.isMinimized)
        }
        return DesktopCaptureEditorModel(name: name, displays: displays, windows: windows, snapshotID: id)
    }

    private func zoneIndices(covering window: WindowSnapshot, on surface: ZoneSurfaceKey, in layout: ZoneLayout.Resolved) -> [Int] {
        func exact(_ indices: [Int]) -> [Int]? { layout.combinedZonesRect(indices) == window.frame ? indices : nil }
        return exact(rememberedIndices(for: window, on: surface, in: layout)) ?? exact(
            layout.rects.indices.filter { index in layout.rects[index].isFiniteNonEmpty && window.frame.contains(layout.rects[index]) }) ?? []
    }

    // --- [PLACEMENT]

    mutating func applyWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspacePlacementRevision += 1
        pendingWorkspacePlacement = WorkspacePlacementPlan(
            revision: workspacePlacementRevision, layout: layout, firstArrivalRank: nextCreationRank, phases: Array(repeating: .resolving, count: layout.apps.count))
        return []
    }

    mutating func placeWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        pendingWorkspacePlacement?.layout = layout
        return reconcileWorkspacePlacement(launchingMissing: true)
    }

    mutating func acceptWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String, owner: ProcessInstance) {
        settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .waiting(owner))
    }

    mutating func refuseWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String) { settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .failed) }

    private mutating func settleWorkspaceLaunch(_ launch: WorkspacePlacementPlan.Launch, as phase: WorkspacePlacementPlan.Phase) {
        let waiting = pendingWorkspacePlacement?.phases.indices(of: .launching(launch))
        waiting?.ranges.joined().forEach { index in pendingWorkspacePlacement?.phases[index] = phase }
    }

    mutating func reconcileWorkspacePlacement(launchingMissing: Bool = false) -> [DesktopEffect] {
        let awaited = pendingWorkspacePlacement.flatMap { plan in
            let expected = plan.expected
            return expected.bundleIDs.isEmpty && expected.pids.isEmpty ? nil : (plan: plan, expected: expected)
        }
        return awaited.map { plan, expected in
            let inventory = projectedWindows { window in
                !window.isFullscreen && edgeHidden[id: window.id] == nil && (expected.pids.contains(window.pid) || expected.bundleIDs.contains(window.bundleID))
            }
            let (matches, launches) = plan.resolve(in: inventory, launchingMissing: launchingMissing)
            let writes = written(matches.map { match in windows[match.windowID].flatMap { window in placeWorkspaceWindow(window, at: match.index) } })
            launches.forEach { index, launch in pendingWorkspacePlacement?.phases[index] = .launching(launch) }
            return writes + OrderedSet(launches.map(\.1)).map { launch in DesktopEffect.launchTarget(target: launch.target, bundleID: launch.bundleID) }
        } ?? []
    }

    private mutating func placeWorkspaceWindow(_ window: WindowSnapshot, at index: Int) -> FrameWriteRequest? {
        (pendingWorkspacePlacement?.layout.apps[index]).flatMap { app in
            pendingWorkspacePlacement?.usedWindows[window.id] = window.creationRank
            let registered = app.displayUUID.flatMap { id in displays.first { display in display.configuration.registeredUUID == id && display.canPresent } }
            let destination = registered ?? activeDisplay.flatMap { $0.isRetired ? nil : $0 }
            let frame = destination.map { display in workspaceFrame(for: app, on: display, usingZones: registered != nil) }
            let request = frame.flatMap { frame in move(window.id, to: frame, on: destination) }
            let write = request.flatMap { request in
                destination.map { target in
                    WorkspacePlacementPlan.Write(revision: workspacePlacementRevision, index: index, request: request, window: window, source: display(id: window.displayID), destination: target)
                }
            }
            let isInPlace = request == nil && window.hasIdentity && window.nativeMembershipConfirmed && frame == window.frame && window.frame.isFiniteNonEmpty && destination?.id == window.displayID
            pendingWorkspacePlacement?.writes.merge(write.map { write in [write.request.windowID: write] } ?? [:]) { _, latest in latest }
            pendingWorkspacePlacement?.phases[index] = write != nil ? .writing : isInPlace ? .placed : .failed
            retainWorkspaceFrame(of: isInPlace ? window.id : nil)
            return request
        }
    }

    private func workspaceFrame(for app: WorkspaceAppSnapshot, on display: Display, usingZones: Bool) -> CGRect {
        (usingZones ? resolvedZones(on: display) : nil).flatMap { zones in app.zoneIndices.allSatisfy { index in zones.rect(at: index) != nil } ? zones.combinedZonesRect(app.zoneIndices) : nil }
            ?? app.normalizedFrame.denormalized(in: display.usableBounds).clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
    }

    mutating func settleWorkspacePlacement(_ write: WorkspacePlacementPlan.Write?, accepted: Bool) {
        let settled = write.flatMap { write in pendingWorkspacePlacement?.writes[write.request.windowID] == write ? write : nil }
        let landed = settled.flatMap { write -> (write: WorkspacePlacementPlan.Write, frame: CGRect)? in
            windows[write.window.id].flatMap { current in
                accepted && current.nativeMembershipConfirmed && current.matches(write.window) && write.source?.isRetired != true && !write.destination.isRetired
                    ? (write: write, frame: current.frame) : nil
            }
        }
        pendingWorkspacePlacement = pendingWorkspacePlacement.map { plan in settled.map { write in plan.settling(write, as: landed == nil ? .failed : .placed) } ?? plan }
        let recorded = landed.map { write, frame in [write.window.id: recordingFrame(frame, after: write.window.frame, for: write.window, on: write.source)] }
        managed.merge(recorded ?? [:]) { _, latest in latest }
        retainWorkspaceFrame(of: landed?.write.window.id)
    }

    private mutating func retainWorkspaceFrame(of id: WindowSnapshot.ID?) {
        let retained = id.flatMap { id in
            let observed = windows[id].flatMap(workspaceKey(for:))
            let home = layoutMode(for: observed) == .float ? nil : managed[id]?.home ?? observed
            return home.map { key in [key: floating(id, in: key).settled] }
        }
        layoutWorkspaces.merge(retained ?? [:]) { _, latest in latest }
    }

    mutating func expireWorkspacePlacement(revision: UInt64) -> [DesktopEffect] {
        pendingWorkspacePlacement = pendingWorkspacePlacement.map { plan in plan.revision == revision ? plan.expired : plan }
        return []
    }

    func workspacePlacementUpdates(since previous: Self) -> [WorkspacePlacementProgress] {
        switch (previous.pendingWorkspacePlacement, pendingWorkspacePlacement) {
        case (let prior?, let current?) where prior.revision != current.revision && prior.hasPending: [prior.summarize(supersededBy: current.revision), current.progress]
        case (let prior, let current?) where prior?.progress != current.progress: [current.progress]
        case (let prior?, nil) where prior.hasPending: [prior.expired.progress]
        case (_, _): []
        }
    }

    func workspacePlacementFeedback(since previous: Self) -> [DesktopEffect] {
        let changed = pendingWorkspacePlacement.flatMap { plan in plan.progress == previous.pendingWorkspacePlacement?.progress ? nil : plan }
        return changed.map { plan in
            let progress = plan.progress
            let counts = String(localized: "\(progress.placed) placed, \(progress.pending) pending, \(progress.failed) failed", bundle: .module)
            return [.showNotice(title: plan.layout.name, subtitle: counts, displayID: activeDisplayID)]
        } ?? []
    }
}
