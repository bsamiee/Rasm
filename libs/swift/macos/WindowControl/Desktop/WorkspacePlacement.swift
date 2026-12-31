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
    fileprivate enum Evidence: Comparable {
        case bundle
        case title
        case document
        case documentAndTitle
    }

    public let bundleID: String
    @Init(.public) public internal(set) var displayUUID: UUID?
    public let normalizedFrame: CGRect
    public var zoneIndices: [Int] = []
    public var launchTarget: WorkspaceLaunchTarget? = nil
    public var windowTitle: String? = nil
    public var documentURL: URL? = nil

    fileprivate func evidence(for window: WindowSnapshot) -> Evidence? {
        switch (documentURL, windowTitle) {
        case (let document?, let title) where window.documentURL?.standardized == document.standardized: title == window.title ? .documentAndTitle : .document
        case (.some, _): nil
        case (nil, let title?): window.title == title ? .title : nil
        case (nil, nil): .bundle
        }
    }
}

@MemberwiseInit(.public) public struct WorkspaceLayoutSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UUID>
    public let name: String
    public let displays: [Display]
    public let apps: [WorkspaceAppSnapshot]

    var persistable: Self { excludingDisplays(Set(displays.filter { display in display.configuration.hasAttachment && display.configuration.registeredUUID == nil }.map(\.uuid))) }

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
    struct Launch: Hashable, Sendable {
        let target: WorkspaceLaunchTarget
        let bundleID: String
    }

    fileprivate struct Match {
        let index: Int
        let windowID: WindowSnapshot.ID
        let evidence: WorkspaceAppSnapshot.Evidence
    }

    enum Phase: Equatable, Sendable {
        case resolving
        case launching
        case waiting(ProcessInstance)
        case writing(FrameWriteRequest, from: WindowSnapshot)
        case placed
        case failed
        case expired

        var awaitsWindow: Bool {
            switch self {
            case .resolving, .waiting: true
            case .launching, .writing, .placed, .failed, .expired: false
            }
        }

        var pending: Bool {
            switch self {
            case .resolving, .launching, .waiting, .writing: true
            case .placed, .failed, .expired: false
            }
        }
    }

    let revision: UInt64
    let layout: WorkspaceLayoutSnapshot
    let firstArrivalRank: Int
    var phases: [Phase]
    var usedWindows: [WindowSnapshot.ID: Int] = [:]
    var writes: [CGWindowID: Int] = [:]

    var hasPending: Bool { phases.contains(where: \.pending) }

    var progress: WorkspacePlacementProgress { summarize(supersededBy: nil) }

    var expired: Self { settling { _, _, phase in phase.pending ? .expired : phase } }

    fileprivate func settling(_ next: (Self, Int, Phase) -> Phase) -> Self {
        var plan = self
        plan.phases = phases.indexed().map { index, phase in next(self, index, phase) }
        return plan
    }

    fileprivate func summarize(supersededBy revision: UInt64?) -> WorkspacePlacementProgress {
        let initial = (placed: 0, failed: 0, expired: 0)
        let (placed, failed, expired) = phases.reduce(initial) { counts, phase in
            switch phase {
            case .placed: (counts.placed + 1, counts.failed, counts.expired)
            case .failed: (counts.placed, counts.failed + 1, counts.expired)
            case .expired: (counts.placed, counts.failed + 1, counts.expired + 1)
            case .resolving, .launching, .waiting, .writing: counts
            }
        }
        return WorkspacePlacementProgress(revision: self.revision, layoutID: layout.id, total: phases.count, placed: placed, failed: failed, expired: expired, supersededBy: revision)
    }

    var expected: (bundleIDs: Set<String>, pids: Set<pid_t>) {
        (
            Set(zip(phases, layout.apps).filter { phase, _ in phase == .resolving }.map(\.1.bundleID)),
            Set(
                phases.compactMap { phase in
                    switch phase {
                    case .waiting(let owner): owner.pid
                    case .resolving, .launching, .writing, .placed, .failed, .expired: nil
                    }
                })
        )
    }

    func expectsWindow(bundleID: String? = nil, pid: pid_t) -> Bool { expected.pids.contains(pid) || bundleID.map(expected.bundleIDs.contains) == true }

    fileprivate func candidates(in windows: [WindowSnapshot]) -> [Match] {
        let byBundle = Dictionary(grouping: windows, by: \.bundleID)
        let byOwner = Dictionary(grouping: windows, by: \.process)
        return phases.indices.flatMap { index -> [Match] in
            let app = layout.apps[index]
            let phase = phases[index]
            let eligible: [WindowSnapshot] =
                switch phase {
                case .resolving: byBundle[app.bundleID, default: []]
                case .waiting(let owner): byOwner[owner, default: []]
                case .launching, .writing, .placed, .failed, .expired: []
                }
            return eligible.compactMap { window in
                let evidence = usedWindows[window.id] == window.creationRank ? nil : app.evidence(for: window)
                return evidence.flatMap { evidence in
                    let match = Match(index: index, windowID: window.id, evidence: evidence)
                    return switch phase {
                    case .resolving: match
                    case .waiting where evidence != .bundle || window.creationRank >= firstArrivalRank: match
                    case .waiting, .launching, .writing, .placed, .failed, .expired: nil
                    }
                }
            }
        }
    }

    fileprivate static func resolvedMatches(in candidates: [Match]) -> [Match] {
        let rounds = sequence(state: candidates) { remaining -> [Match]? in
            let bySlot = Dictionary(grouping: remaining, by: \.index)
            let byWindow = Dictionary(grouping: remaining, by: \.windowID).compactMapValues(Self.strongest)
            let unique = bySlot.values.compactMap(Self.strongest).filter { match in byWindow[match.windowID]?.index == match.index }
            switch unique.first {
            case nil: return nil
            case .some:
                let occupied = Set(unique.map(\.windowID))
                let assigned = Set(unique.map(\.index))
                remaining.removeAll { match in occupied.contains(match.windowID) || assigned.contains(match.index) }
                return unique
            }
        }
        return rounds.flatMap(\.self).sorted { lhs, rhs in lhs.index < rhs.index }
    }

    private static func strongest(_ candidates: [Match]) -> Match? {
        let best = candidates.max { lhs, rhs in lhs.evidence < rhs.evidence }
        return best.flatMap { match in candidates.lazy.filter { $0.evidence == match.evidence }.dropFirst().first == nil ? match : nil }
    }

    func launch(for index: Int) -> Launch {
        let app = layout.apps[index]
        return Launch(target: app.launchTarget ?? .appBundle(bundleID: app.bundleID), bundleID: app.bundleID)
    }

    func write(settledBy request: FrameWriteRequest) -> (index: Int, source: WindowSnapshot, isRequested: Bool)? {
        writes[request.windowID].flatMap { index in
            switch phases[index] {
            case .writing(let expected, let source): (index, source, expected == request)
            case .resolving, .launching, .waiting, .placed, .failed, .expired: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [LAYOUTS]

    func workspaceLayout(named name: String) -> WorkspaceLayoutSnapshot? {
        workspaceLayouts.values.filter { layout in layout.name.caseInsensitiveCompare(name) == .orderedSame }.min { lhs, rhs in lhs.id < rhs.id }
    }

    mutating func saveWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspaceLayouts[layout.id] = layout
        return [.persistWorkspaceLayout(layout)]
    }

    mutating func finishWorkspaceCapture(_ opening: UUID, saving layout: WorkspaceLayoutSnapshot?) -> [DesktopEffect] {
        let isOpen = interactionMode[case: \.capturingWorkspace]?.opening == opening
        interactionMode = isOpen ? .idle : interactionMode
        return (isOpen ? layout : nil).map { layout in saveWorkspaceLayout(layout) + [captured(layout)] } ?? []
    }

    private func captured(_ layout: WorkspaceLayoutSnapshot) -> DesktopEffect {
        .flashToast(title: layout.name, subtitle: String(localized: "Captured \(layout.apps.count) windows", bundle: .module), displayID: activeDisplayID)
    }

    mutating func captureWorkspaceLayout(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        let snapshot = captureModel(named: name, id: id).snapshot
        return saveWorkspaceLayout(snapshot) + [captured(snapshot)]
    }

    mutating func beginWorkspaceCapture(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        let capture = captureModel(named: name, id: id)
        interactionMode = .capturingWorkspace(capture)
        return teardown
    }

    private func captureModel(named name: String, id: WorkspaceLayoutSnapshot.ID) -> DesktopCaptureEditorModel<WindowSnapshot.ID> {
        let windows: [DesktopCaptureCandidate<WindowSnapshot.ID>] = projectedWindows().compactMap { window in
            display(for: window).map { display in
                DesktopCaptureCandidate(
                    id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, display: display,
                    launchTarget: window.documentURL.map { url in url.isFileURL ? .file(url: url) : .url(url: url) } ?? .appBundle(bundleID: window.bundleID),
                    zones: zoneIndices(covering: window, on: display), documentURL: window.documentURL)
            }
        }
        return DesktopCaptureEditorModel(name: name, displays: displays, windows: windows, snapshotID: id)
    }

    private func zoneIndices(covering window: WindowSnapshot, on display: Display) -> [Int] {
        let remembered = rememberedZones(for: window, on: display)?.selection.indices ?? []
        return resolvedZones(on: display, in: window.spaceID).flatMap { zones in
            let contained = zones.rects.indices.filter { index in zones.rects[index].isFiniteNonEmpty && window.frame.contains(zones.rects[index]) }
            return [remembered, contained].first { indices in zones.combinedZonesRect(indices) == window.frame }
        } ?? []
    }

    // --- [PLACEMENT]

    mutating func applyWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspacePlacementRevision += 1
        pendingWorkspacePlacement = WorkspacePlacementPlan(
            revision: workspacePlacementRevision, layout: layout, firstArrivalRank: nextCreationRank, phases: Array(repeating: .resolving, count: layout.apps.count))
        return reconcileWorkspacePlacement(launchingMissing: true)
    }

    mutating func acceptWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String, owner: ProcessInstance) {
        settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .waiting(owner))
    }

    mutating func refuseWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String) { settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .failed) }

    private mutating func settleWorkspaceLaunch(_ launch: WorkspacePlacementPlan.Launch, as phase: WorkspacePlacementPlan.Phase) {
        pendingWorkspacePlacement = pendingWorkspacePlacement?.settling { plan, index, held in held == .launching && plan.launch(for: index) == launch ? phase : held }
    }

    mutating func reconcileWorkspacePlacement(launchingMissing: Bool = false) -> [DesktopEffect] {
        switch pendingWorkspacePlacement {
        case let plan? where plan.phases.contains(where: \.awaitsWindow):
            let expected = plan.expected
            let inventory = projectedWindows { window in
                !window.isFullscreen && stash[id: window.id] == nil && (expected.pids.contains(window.pid) || expected.bundleIDs.contains(window.bundleID))
            }
            let candidates = plan.candidates(in: inventory)
            let matches = WorkspacePlacementPlan.resolvedMatches(in: candidates)
            let writes = written(matches.map { match in windows[match.windowID].flatMap { window in placeWorkspaceWindow(window, at: match.index) } })
            let missing: [Int] =
                (launchingMissing ? pendingWorkspacePlacement : nil).map { current in
                    let assigned = Set(matches.map(\.windowID))
                    let available = Set(candidates.lazy.filter { !assigned.contains($0.windowID) }.map(\.index))
                    return current.phases.indices.filter { index in current.phases[index] == .resolving && !available.contains(index) }
                } ?? []
            missing.forEach { index in pendingWorkspacePlacement?.phases[index] = .launching }
            let launches = OrderedSet(missing.map(plan.launch(for:)))
            return writes + launches.map { launch in DesktopEffect.launchTarget(target: launch.target, bundleID: launch.bundleID) }
        case .some, nil: return []
        }
    }

    private mutating func placeWorkspaceWindow(_ window: WindowSnapshot, at index: Int) -> FrameWriteRequest? {
        (pendingWorkspacePlacement?.layout.apps[index]).flatMap { app in
            pendingWorkspacePlacement?.usedWindows[window.id] = window.creationRank
            let registered = app.displayUUID.flatMap { id in displays.first { display in display.configuration.registeredUUID == id } }
            let display = registered ?? activeDisplay
            let frame = display.map { display in workspaceFrame(for: app, on: display, usingZones: registered != nil) }
            let request = frame.flatMap { frame in move(window.id, to: frame, on: display, history: .record, reasserting: display?.id != window.displayID) }
            let unchanged = frame == window.frame && frame?.isFiniteNonEmpty == true && display?.id == window.displayID
            let settled = request.map { WorkspacePlacementPlan.Phase.writing($0, from: window) } ?? (unchanged ? .placed : .failed)
            pendingWorkspacePlacement?.phases[index] = settled
            pendingWorkspacePlacement?.writes[window.id.rawValue] = request.map { _ in index }
            retainWorkspaceFrame(of: settled == .placed ? window.id : nil)
            return request
        }
    }

    private func workspaceFrame(for app: WorkspaceAppSnapshot, on display: Display, usingZones: Bool) -> CGRect {
        (usingZones ? resolvedZones(on: display) : nil).flatMap { zones in
            app.zoneIndices.allSatisfy { index in zones.rects.indices.contains(index) && zones.rects[index].isFiniteNonEmpty } ? zones.combinedZonesRect(app.zoneIndices) : nil
        } ?? app.normalizedFrame.denormalized(in: display.usableBounds).clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
    }

    mutating func settleWorkspacePlacement(_ placement: (index: Int, source: WindowSnapshot, isRequested: Bool)?, accepted: Bool) {
        let isPlaced = placement.map { _, source, isRequested in accepted && isRequested && windows[source.id].map { window in window.isSameOccupant(as: source) } == true } == true
        pendingWorkspacePlacement = pendingWorkspacePlacement?.settling { _, index, held in index == placement?.index ? (isPlaced ? .placed : .failed) : held }
        retainWorkspaceFrame(of: isPlaced ? placement?.source.id : nil)
    }

    private mutating func retainWorkspaceFrame(of id: WindowSnapshot.ID?) {
        let retained = id.flatMap { id in
            let observed = windows[id].flatMap(workspaceKey(for:))
            return layoutMode(for: observed) == .float ? nil : (managed[id]?.home ?? observed).map { key in [key: floating(id, in: key).settled] }
        }
        layoutWorkspaces.merge(retained ?? [:]) { _, next in next }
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
        default: []
        }
    }

    func workspacePlacementFeedback(since previous: Self) -> [DesktopEffect] {
        switch (pendingWorkspacePlacement?.layout.name, pendingWorkspacePlacement?.progress) {
        case (let name?, let progress?) where previous.pendingWorkspacePlacement?.progress != progress:
            let counts = String(localized: "\(progress.placed) placed, \(progress.pending) pending, \(progress.failed) failed", bundle: .module)
            return [.flashToast(title: name, subtitle: counts, displayID: activeDisplayID)]
        case (_, _): return []
        }
    }
}
