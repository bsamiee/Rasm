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

struct HiddenWindowRecord: Codable, Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let alpha: Float
    var process: ProcessInstance?
    var connection: Int32?

    func conflict(with window: WindowRecord?, isLiving: (ProcessInstance?) throws(WindowServerError) -> Bool = WindowServerSession.isLiving) -> WindowServerError? {
        let isSameOwner = window.map { window in
            id == window.id && pid == window.ownerPID && (connection ?? 0 == 0 || window.ownerConnection == 0 || connection == window.ownerConnection)
        } == true
        let isAlive = Result { () throws(WindowServerError) in try isLiving(process?.pid == pid ? process : nil) }.success
        let isConfirmed = isAlive == true && connection ?? 0 != 0 && connection == window?.ownerConnectionID
        return isSameOwner && isAlive != false ? isConfirmed ? nil : .unanswered : .noSuchProcess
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
        recorded.withLock { recorded in recorded = windows }
        try WindowServerError.catching {
            switch windows.first {
            case .some: try file?.write(windows)
            case nil: _ = try file?.remove()
            }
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

// --- [FRAMES]

struct FrameBatch: Sendable {
    let requests: [FrameWriteRequest]
    let desktop: DesktopState
    let policy: FrameWritePolicy
    let session: WindowServerSession

    func write(motion: FrameMotion, excluding gone: Set<CGWindowID> = [], onSettled: @MainActor (FrameWriteReport) -> Void = { _ in }) async -> FrameWriteReport {
        let ids = requests.map(\.windowID).filter { id in !gone.contains(id) }
        let current = Result { () throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            try WindowServerError.checkCancellation()
            return try ids.isEmpty ? [] : session.connection.windows(.ids(ids), reading: [])
        }
        let aimed = requests.map { request -> (id: CGWindowID, target: Result<FrameWriteRequest, WindowServerError>) in
            (request.windowID, Result { () throws(WindowServerError) in try target(of: request, in: gone.contains(request.windowID) ? nil : current.get()) })
        }
        let refusals = aimed.compactMap { id, target in target.failure.map { error in (id, FrameWriteOutcome.failure(error)) } }
        let failures = Dictionary(uniqueKeysWithValues: refusals)
        await onSettled(FrameWriteReport(outcomes: failures))
        let targets = aimed.compactMap { _, target in target.success }
        let report =
            targets.isEmpty
            ? FrameWriteReport()
            : await session.connection.setFrames(targets, motion: motion, policy: policy, in: desktop.displays, clock: session.clock) { report in await onSettled(report) }
        return FrameWriteReport(outcomes: report.outcomes.merging(failures) { _, refusal in refusal }, restorationFailures: report.restorationFailures)
    }

    private func target(of request: FrameWriteRequest, in current: IdentifiedArrayOf<WindowRecord>?) throws(WindowServerError) -> FrameWriteRequest {
        let owner = try WindowServerError.require(current == nil ? nil : desktop.windows[.init(rawValue: request.windowID)].flatMap { window in window.pid == request.pid ? window : nil }, or: .noSuchProcess)
        let source = try WindowServerSession.confirm(owner, in: current?[id: request.windowID])
        return FrameWriteRequest(source, to: request.targetFrame, animates: request.animates, mode: request.mode, placement: request.placement, expectedProcess: owner.process)
    }

    func moves(excluding unresolved: Set<CGWindowID>) throws(WindowServerError) -> [WindowMove] {
        let candidates = requests.reversed().filter { request in request.animates && request.targetFrame.isFiniteNonEmpty && !unresolved.contains(request.windowID) }
        let sources: IdentifiedArrayOf<WindowRecord> = try candidates.isEmpty ? [] : session.connection.windows(.ids(candidates.map(\.windowID)), reading: [.cornerRadii])
        return candidates.compactMap { request in
            let source = sources[id: request.windowID].flatMap { source in (try? target(of: request, in: sources)) == nil ? nil : source }
            return source.flatMap { source in
                let isMoving = source.bounds.isFiniteNonEmpty && source.bounds != request.targetFrame && source.alpha > 0 && source.alpha <= 1 && isAttached(source.bounds, request.targetFrame)
                return (isMoving ? desktop.windows[.init(rawValue: request.windowID)] : nil).map { owner in
                    WindowMove(
                        window: owner.with { window in
                            (window.frame, window.opacity, window.cornerRadii) = (source.bounds, source.alpha, source.cornerRadii ?? desktop.policy.fallbackWindowCornerRadii)
                        }, to: request.targetFrame)
                }
            }
        }
    }

    func isAttached(_ source: CGRect, _ target: CGRect) -> Bool {
        let displays = desktop.displays.filter { display in display.bounds.intersects(source.union(target)) }
        return [source, target].allSatisfy { frame in displays.contains { display in display.bounds.intersects(frame) } } && displays.allSatisfy(\.configuration.isCurrentAttachment)
    }
}

// --- [PROXIES]

@MainActor final class WindowAnimation {
    private let batch: FrameBatch
    private let pictures: ProxyAnimatorOverlay?
    private var active: [WindowMove]
    private var unresolved: [HiddenWindowRecord]
    private var gone: Set<CGWindowID> = []
    private var attempted: Set<CGWindowID> = []
    private var covered: Set<UUID> = []
    private var failures: [WindowServerError] = []
    private var progress = 0.0
    private var isUpdating = false

    private var session: WindowServerSession { batch.session }

    init(of moves: [WindowMove], showing pictures: ProxyAnimatorOverlay?, pending: [HiddenWindowRecord], for batch: FrameBatch) {
        (active, self.pictures, unresolved, self.batch) = (moves, pictures, pending, batch)
    }

    func run(_ motion: FrameMotion) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
        defer { pictures?.dismiss() }
        do throws(WindowServerError) {
            try open()
            try WindowServerError.checkCancellation()
        } catch {
            let cleanup = WindowServerError.failure { () throws(WindowServerError) in try session.alphas.record(unresolved) }
            return (await batch.write(motion: .instant, excluding: gone), [error, cleanup].compactMap(\.self))
        }
        pictures?.show { [weak self] in self?.reconcile() }
        _ = await motion.steps(clock: session.clock).first { @MainActor @Sendable position in
            self.step(to: position)
            return self.active.isEmpty || !self.failures.isEmpty || Task.isCancelled
        }
        failures += [WindowServerError.failure(of: WindowServerError.checkCancellation)].compactMap(\.self)
        let report = attempted.isEmpty ? await settle() : await withTaskCancellationShield { await settle() }
        return (report, failures)
    }

    private func save() throws(WindowServerError) { try session.alphas.record(unresolved + active.map(\.original)) }

    private func step(to position: Double) {
        progress = position
        pictures?.advance(to: progress, keeping: Set(active.compactMap(\.window.instance)))
        reconcile()
    }

    private func open() throws(WindowServerError) {
        let (listed, uncertain) = try conflicts()
        active.removeAll { move in
            let row = listed[id: move.id]
            return gone.contains(move.id) || row?.bounds != move.from || row?.alpha != move.window.opacity || !batch.isAttached(move.from, move.to)
        }
        session.hud.removeBorder(for: gone, in: batch.desktop)
        pictures?.advance(to: progress, keeping: Set(active.compactMap(\.window.instance)))
        try WindowServerError(uncertain)?.raise()
        try save()
    }

    private func conflicts() throws(WindowServerError) -> (listed: IdentifiedArrayOf<WindowRecord>, uncertain: [WindowServerError]) {
        let listed: IdentifiedArrayOf<WindowRecord> = try active.isEmpty ? [] : session.connection.windows(.ids(active.map(\.id)), reading: [])
        let conflicts = active.compactMap { move in move.original.conflict(with: listed[id: move.id]).map { error in (move.id, error) } }
        gone.formUnion(conflicts.filter { _, error in error == .noSuchProcess }.map(\.0))
        return (listed, conflicts.map(\.1).filter { error in error != .noSuchProcess })
    }

    private func reconcile() {
        let isIdle = !isUpdating && !active.isEmpty
        let update = isIdle ? refresh : nil
        isUpdating = isUpdating || isIdle
        defer { isUpdating = isUpdating && !isIdle }
        do throws(WindowServerError) { try update?() } catch {
            failures.append(error)
            retire(Set(active.map(\.id)))
        }
    }

    private func refresh() throws(WindowServerError) {
        let (listed, uncertain) = try conflicts()
        retire(gone)
        try WindowServerError(uncertain)?.raise()
        try WindowServerError.require(active.allSatisfy { move in batch.isAttached(move.from, move.to) }, .cancelled)
        let live = (pictures?.presented ?? []).intersection(active.compactMap(\.window.instance))
        let operations = active.flatMap { move -> [WindowTransactionOperation] in
            let (isShown, wasShown) = (move.window.instance.map(live.contains) == true, move.window.instance.map(covered.contains) == true)
            let transform = listed[id: move.id].map { row in WindowTransactionOperation.transform(move.id, move.transform(at: Float(progress), from: row.bounds)) }
            return isShown ? wasShown ? [] : [.alpha(move.id, 0)] : [transform, wasShown ? .alpha(move.id, move.window.opacity) : nil].compactMap(\.self)
        }
        attempted.formUnion(operations.isEmpty ? [] : active.map(\.id))
        let hud = operations.isEmpty ? nil : session.hud
        try hud?.commit(operations, moving: active, at: progress, on: session.connection)
        covered = live
    }

    private func retire(_ ids: Set<CGWindowID>) {
        let (kept, retiring) = active.partitioned { move in ids.contains(move.id) }
        active = kept
        covered.subtract(retiring.compactMap(\.window.instance))
        let restoration = session.alphas.reveal(retiring.filter { move in attempted.contains(move.id) && !gone.contains(move.id) }.map(\.original))
        gone.formUnion(restoration.gone)
        unresolved += restoration.pending
        failures += [restoration.failure, retiring.isEmpty ? nil : WindowServerError.failure(of: save)].compactMap(\.self)
        pictures?.advance(to: progress, keeping: Set(active.compactMap(\.window.instance)))
        session.hud.removeBorder(for: gone, in: batch.desktop)
    }

    private func settle() async -> FrameWriteReport {
        let written = await batch.write(motion: .instant, excluding: gone) { report in
            self.gone.formUnion(report.outcomes.filter { _, outcome in outcome == .failure(.noSuchProcess) }.keys)
            self.retire(Set(report.outcomes.keys))
            self.reconcile()
        }
        retire(Set(active.map(\.id)))
        return FrameWriteReport(
            outcomes: written.outcomes.merging(gone.map { id in (id, FrameWriteOutcome.failure(.noSuchProcess)) }) { _, retired in retired }, restorationFailures: written.restorationFailures)
    }
}
