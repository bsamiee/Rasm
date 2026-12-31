internal import Algorithms
internal import Clocks
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class WindowAnimation {
    private let batch: FrameBatch
    private let pictures: ProxyAnimatorOverlay?
    private var active: [WindowMove]
    private var instances: Set<UUID> = []
    private var unresolved: [HiddenWindowRecord]
    private var gone: Set<CGWindowID> = []
    private var attempted: Set<CGWindowID> = []
    private var covered: Set<UUID> = []
    private var failures: [WindowServerError] = []
    private var progress = 0.0
    private var isUpdating = false

    init(of moves: [WindowMove], showing pictures: ProxyAnimatorOverlay?, pending: [HiddenWindowRecord], for batch: FrameBatch) {
        (active, self.pictures, unresolved, self.batch) = (moves, pictures, pending, batch)
    }

    private var session: WindowServerSession { batch.session }

    func run(_ motion: FrameMotion) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
        defer { pictures?.dismiss() }
        do throws(WindowServerError) {
            try open()
            try WindowServerError.checkCancellation()
        } catch {
            let cleanup = WindowServerError.failure { () throws(WindowServerError) in try session.alphas.record(unresolved) }
            active.removeAll()
            return (await settle(), [error, cleanup].compactMap(\.self))
        }
        pictures?.show { [weak self] in self?.reconcile() }
        _ = await motion.steps(clock: session.clock).first { @MainActor @Sendable position in
            step(to: position)
            return active.isEmpty || !failures.isEmpty || Task.isCancelled
        }
        failures += [WindowServerError.failure(of: WindowServerError.checkCancellation)].compactMap(\.self)
        let report = attempted.isEmpty ? await settle() : await withTaskCancellationShield { await settle() }
        return (report, failures)
    }

    private func open() throws(WindowServerError) {
        let (listed, uncertain) = try conflicts()
        active.removeAll { move in
            let row = listed[id: move.id]
            return gone.contains(move.id) || row?.bounds != move.from || row?.alpha != move.window.opacity || !batch.isAttached(move.from, move.to)
        }
        session.hud.removeBorder(for: gone, in: batch.desktop)
        instances = Set(active.lazy.compactMap(\.window.instance))
        pictures?.advance(to: progress, keeping: instances)
        try WindowServerError(uncertain)?.raise()
        try save()
    }

    private func step(to position: Double) {
        progress = position
        pictures?.advance(to: progress, keeping: instances)
        reconcile()
    }

    private func reconcile() {
        let update = isUpdating || active.isEmpty ? nil : refresh
        do throws(WindowServerError) { try update?() } catch {
            failures.append(error)
            retire()
        }
    }

    private func refresh() throws(WindowServerError) {
        isUpdating = true
        defer { isUpdating = false }
        let (listed, uncertain) = try conflicts()
        retire(gone)
        try WindowServerError(uncertain)?.raise()
        try WindowServerError.require(active.allSatisfy { move in batch.isAttached(move.from, move.to) }, .cancelled)
        let live = pictures?.presented.intersection(instances) ?? []
        let changing = active.filter { move in move.window.instance.map { instance in live.contains(instance) && covered.contains(instance) } != true }
        let operations = changing.flatMap { move -> [WindowTransactionOperation] in
            let isShown = move.window.instance.map(live.contains) == true
            let wasShown = move.window.instance.map(covered.contains) == true
            return isShown
                ? [.alpha(move.id, 0)]
                : [
                    listed[id: move.id].map { row in WindowTransactionOperation.transform(move.id, move.transform(at: Float(progress), from: row.bounds)) },
                    wasShown ? .alpha(move.id, move.window.opacity) : nil
                ].compactMap(\.self)
        }
        attempted.formUnion(changing.map(\.id))
        try session.hud.commit(operations, moving: active, at: progress, on: session.connection)
        covered = live
    }

    private func conflicts() throws(WindowServerError) -> (listed: IdentifiedArrayOf<WindowRecord>, uncertain: [WindowServerError]) {
        let listed: IdentifiedArrayOf<WindowRecord> = try active.isEmpty ? [] : session.connection.windows(.ids(active.map(\.id)), reading: [])
        let conflicts: [(id: CGWindowID, error: WindowServerError)] = active.compactMap { move in move.original.conflict(with: listed[id: move.id]).map { error in (move.id, error) } }
        let (uncertain, departed) = conflicts.partitioned { $0.error == .noSuchProcess }
        gone.formUnion(departed.lazy.map(\.id))
        return (listed, uncertain.map(\.error))
    }

    private func retire(_ ids: Set<CGWindowID>? = nil) {
        let partition: ([WindowMove], [WindowMove])? = ids.map { ids in ids.isEmpty ? (active, []) : active.partitioned { move in ids.contains(move.id) } }
        switch partition ?? ([], active) {
        case (_, let retiring) where retiring.isEmpty: ()
        case (let kept, let retiring):
            active = kept
            instances.subtract(retiring.lazy.compactMap(\.window.instance))
            covered.formIntersection(instances)
            let restoration = session.alphas.reveal(retiring.filter { move in attempted.contains(move.id) && !gone.contains(move.id) }.map(\.original))
            gone.formUnion(restoration.gone)
            unresolved += restoration.pending
            failures += [restoration.failure, WindowServerError.failure(of: save)].compactMap(\.self)
            pictures?.advance(to: progress, keeping: instances)
            session.hud.removeBorder(for: gone, in: batch.desktop)
        }
    }

    private func settle() async -> FrameWriteReport {
        let written = await batch.write(motion: .instant, excluding: gone) { report in
            gone.formUnion(report.outcomes.filter { _, outcome in outcome == .failure(.noSuchProcess) }.keys)
            retire(Set(report.outcomes.keys))
            reconcile()
        }
        retire()
        return FrameWriteReport(
            outcomes: written.outcomes.merging(gone.map { id in (id, FrameWriteOutcome.failure(.noSuchProcess)) }) { _, retired in retired }, restorationFailures: written.restorationFailures)
    }

    private func save() throws(WindowServerError) { try session.alphas.record(unresolved + active.map(\.original)) }
}

struct FrameBatch: Sendable {
    let requests: [FrameWriteRequest]
    let desktop: DesktopState
    let policy: FrameWritePolicy
    let session: WindowServerSession

    func write(motion: FrameMotion, excluding gone: Set<CGWindowID> = [], onSettled: @MainActor (FrameWriteReport) -> Void = { _ in }) async -> FrameWriteReport {
        let active = gone.isEmpty ? requests : requests.filter { request in !gone.contains(request.windowID) }
        let targets = active.keyed(by: \.windowID)
        return await session.connection.submit(
            active.map(\.windowID), motion: motion, policy: policy, displays: desktop.displays, clock: session.clock, onSettled: { report in await onSettled(report) },
            request: { source throws(WindowServerError) in
                let request = try WindowServerError.require(targets[source.id], or: .absent)
                let window = try confirmed(request, in: source)
                return FrameWriteRequest(source, to: request.targetFrame, animates: request.animates, mode: request.mode, placement: request.placement, expectedProcess: window.process)
            })
    }

    func moves(excluding unresolved: Set<CGWindowID>) throws(WindowServerError) -> [WindowMove] {
        let candidates = requests.reversed().filter { request in request.animates && request.targetFrame.isFiniteNonEmpty && !unresolved.contains(request.windowID) }
        let sources: IdentifiedArrayOf<WindowRecord> = try candidates.isEmpty ? [] : session.connection.windows(.ids(candidates.map(\.windowID)), reading: [.cornerRadii])
        return candidates.compactMap { request in
            sources[id: request.windowID].flatMap { source in
                let owner = try? confirmed(request, in: source)
                let isMoving = source.bounds.isFiniteNonEmpty && source.bounds != request.targetFrame && source.alpha > 0 && source.alpha <= 1 && isAttached(source.bounds, request.targetFrame)
                return (isMoving ? owner : nil).map { window in
                    WindowMove(
                        window: window.with { window in
                            (window.frame, window.opacity, window.cornerRadii) = (source.bounds, source.alpha, source.cornerRadii ?? desktop.policy.fallbackWindowCornerRadii)
                        }, to: request.targetFrame)
                }
            }
        }
    }

    func isAttached(_ source: CGRect, _ target: CGRect) -> Bool {
        let region = source.union(target)
        let displays = desktop.displays.filter { display in display.bounds.intersects(region) }
        return [source, target].allSatisfy { frame in displays.contains { display in display.bounds.intersects(frame) } } && displays.allSatisfy(\.configuration.isCurrentAttachment)
    }

    private func confirmed(_ request: FrameWriteRequest, in record: WindowRecord) throws(WindowServerError) -> WindowSnapshot {
        let owner = try WindowServerError.require(desktop.windows[.init(rawValue: request.windowID)], or: .noSuchProcess)
        try WindowServerError.require(owner.pid == request.pid, .noSuchProcess)
        _ = try WindowServerSession.confirm(owner, in: record)
        return owner
    }
}

final class WindowAlphaJournal: Sendable {
    private let file: JSONFile<[HiddenWindowRecord]>?
    private let connection: ServerConnection
    private let recorded = Mutex<[HiddenWindowRecord]>([])

    init(at path: FilePath?, on connection: ServerConnection) { (file, self.connection) = (path.map { path in JSONFile(path.url) }, connection) }

    func pending() throws(WindowServerError) -> [HiddenWindowRecord] {
        try file.map { file throws(WindowServerError) in try WindowServerError.catching { try file.read() ?? [] } } ?? recorded.withLock(\.self)
    }

    func record(_ windows: [HiddenWindowRecord]) throws(WindowServerError) {
        switch (file, windows.isEmpty) {
        case (nil, _): recorded.withLock { recorded in recorded = windows }
        case (let file?, true): _ = try WindowServerError.catching { try file.remove() }
        case (let file?, false): try WindowServerError.catching { try file.write(windows) }
        }
    }

    func restore() throws(WindowServerError) {
        let windows = try pending()
        let restored = reveal(windows)
        let journal = windows.isEmpty ? nil : self
        let unrecorded = WindowServerError.failure { () throws(WindowServerError) in try journal?.record(restored.pending) }
        try WindowServerError([restored.failure, unrecorded])?.raise()
    }

    func reveal(_ windows: [HiddenWindowRecord]) -> (pending: [HiddenWindowRecord], gone: Set<CGWindowID>, failure: WindowServerError?) {
        do throws(WindowServerError) {
            let listed: IdentifiedArrayOf<WindowRecord> = try windows.isEmpty ? [] : connection.windows(.ids(windows.map(\.id)), reading: [])
            let refused = windows.compactMap { window in
                (window.conflict(with: listed[id: window.id])
                    ?? WindowServerError.failure { () throws(WindowServerError) in
                        try connection.performTransaction([.transform(window.id, .identity), .alpha(window.id, window.alpha)], synchronous: true)
                    }).map { error in (window: window, error: error) }
            }
            let (pending, gone) = refused.partitioned { _, error in error == .noSuchProcess }
            return (pending.map(\.window), Set(gone.map(\.window.id)), pending.isEmpty ? nil : .recoveryPending(pending.map(\.error)))
        } catch { return (windows, [], .recoveryPending([error])) }
    }
}

struct HiddenWindowRecord: Codable, Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let alpha: Float
    var process: ProcessInstance?
    var connection: Int32?

    func conflict(with window: WindowRecord?, isLiving: (ProcessInstance?) throws(WindowServerError) -> Bool = WindowServerSession.isLiving) -> WindowServerError? {
        let isSameOwner = window.map { window in id == window.id && pid == window.ownerPID && (connection ?? 0 == 0 || window.ownerConnection == 0 || connection == window.ownerConnection) } == true
        return WindowServerError.failure { () throws(WindowServerError) in
            try WindowServerError.require(isSameOwner, .noSuchProcess)
            try WindowServerError.require(process?.pid == pid, .unanswered)
            try WindowServerError.require(isLiving(process), .noSuchProcess)
            try WindowServerError.require(connection != nil && connection == window?.ownerConnectionID, .unanswered)
        }
    }
}
