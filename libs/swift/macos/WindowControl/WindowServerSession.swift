internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Clocks
internal import Color
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import Imaging
internal import Privacy
internal import Processes
internal import Rendering
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

struct HiddenWindow: Codable, Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let alpha: Float
    var process: ProcessInstance?
    var connection: Int32?

    func conflict(with window: WindowRecord?) -> WindowServerError? {
        switch window {
        case let window? where id == window.id && pid == window.ownerPID && (connection == nil || window.ownerConnectionID == nil || connection == window.ownerConnectionID):
            switch Result(catching: { try process?.presence() }) {
            case .success(.gone), .success(.replaced), .success(.zombie): .noSuchProcess
            case .success(.living), .success(nil): connection == nil || window.ownerConnectionID != nil ? nil : .unanswered
            case .failure: .unanswered
            }
        default: .noSuchProcess
        }
    }
}

struct WindowServerSession: Sendable {
    let connection: ServerConnection
    let wallpaper: WallpaperPaletteService
    let parkRegistry: UnmanagedSpaceRegistry
    private let menuBar: MenuBarClearanceMonitor
    private let hud: HUDPresenter
    private let clock: AnyClock<Duration>
    private let hidden: JSONFile<[HiddenWindow]>?
    let logger = Logger(subsystem: "WindowControl", category: "Session")

    init(stateDirectory: FilePath?, hud: HUDPresenter, overlays: WindowSettings.Overlays, clock: AnyClock<Duration>) async throws(WindowServerError) {
        connection = try ServerConnection()
        parkRegistry = UnmanagedSpaceRegistry(connection: connection, stateDirectory: stateDirectory)
        wallpaper = WallpaperPaletteService(capture: CaptureService(connection: connection))
        menuBar = MenuBarClearanceMonitor(connection: connection)
        self.hud = hud
        self.clock = clock
        hidden = stateDirectory.map { directory in JSONFile(directory.appending("hidden-windows.json").url) }
        let parked = await WindowServerError.failure { () async throws(WindowServerError) in _ = try await parkRegistry.recoverPendingJournal() }
        let animated = WindowServerError.failure { () throws(WindowServerError) in try restoreHiddenWindows() }
        let (failures, pending) = [parked, animated].compactMap(\.self).partitioned { $0.is(\.recoveryPending) }
        pending.forEach { failure in logger.warning("Windows remain pending recovery: \(String(describing: failure), privacy: .public)") }
        do throws(WindowServerError) {
            switch WindowServerError(failures) {
            case let failure?: throw failure
            case nil:
                try WindowServerError.checkCancellation()
                try await hud.configure(overlays)
            }
            try WindowServerError.checkCancellation()
        } catch {
            let cleanup = await withTaskCancellationShield {
                defer { await connection.finish() }
                await hud.shutdown()
                return await WindowServerError.failure { () async throws(WindowServerError) in try await parkRegistry.shutdown() }
            }
            throw error.adding([cleanup])
        }
    }

    // --- [RESTORATION]

    func close() async throws(WindowServerError) {
        defer { await connection.finish() }
        _ = try await WindowServerError.combine(
            Result { () async throws(WindowServerError) in try await parkRegistry.shutdown() }, Result { () throws(WindowServerError) in try restoreHiddenWindows() })
    }

    private func record(_ windows: [HiddenWindow]) throws(WindowServerError) {
        try WindowServerError.catching {
            switch windows {
            case []: _ = try hidden?.remove()
            default: try hidden?.write(windows)
            }
        }
    }

    private func restoreHiddenWindows() throws(WindowServerError) {
        switch try WindowServerError.catching({ try hidden?.read() ?? [] }) {
        case []: return
        case let recorded:
            let restored = restore(recorded)
            let saved = WindowServerError.failure { () throws(WindowServerError) in try record(restored.pending) }
            switch WindowServerError([restored.failure, saved].compactMap(\.self)) {
            case let failure?: throw failure
            case nil: return
            }
        }
    }

    private func restore(_ windows: [HiddenWindow]) -> (pending: [HiddenWindow], gone: Set<CGWindowID>, failure: WindowServerError?) {
        let listing = Result { () throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in try windows.isEmpty ? [] : connection.windows(.ids(windows.map(\.id)), reading: []) }
        switch listing {
        case .failure(let error): return (windows, [], error)
        case .success(let listed):
            let unresolved = windows.compactMap { window -> (window: HiddenWindow, error: WindowServerError, gone: Bool)? in
                let conflict = window.conflict(with: listed[id: window.id])
                let failure =
                    conflict
                    ?? WindowServerError.failure { () throws(WindowServerError) in
                        try connection.performTransaction([.transform(window.id, .identity), .alpha(window.id, window.alpha)], synchronous: true)
                    }
                return failure.map { (window, $0, conflict == .noSuchProcess) }
            }
            let (pending, gone) = unresolved.partitioned(by: \.gone)
            return (pending.map(\.window), Set(gone.map(\.window.id)), pending.isEmpty ? nil : .recoveryPending(pending.map(\.error)))
        }
    }

    // --- [EFFECTS]

    func perform(_ effect: DesktopEffect, in desktop: DesktopState) async throws(WindowControlError) {
        let settings = desktop.settings
        func window(_ id: WindowSnapshot.ID, of pid: pid_t? = nil) throws(WindowServerError) -> WindowRecord {
            switch desktop.windows[id] {
            case let snapshot? where pid == nil || snapshot.pid == pid: try current(snapshot)
            default: throw .absent
            }
        }
        func currentPID(_ pid: pid_t) throws(WindowServerError) -> pid_t {
            switch (effect, desktop.applications.first { $0.pid == pid }) {
            case (.performSystemCommand(let id, _, _), _): try window(id, of: pid).ownerPID
            case (_, let app?) where app.process?.hasExited != true && (app.launchDate == nil || NSRunningApplication(processIdentifier: pid)?.launchDate == app.launchDate): pid
            default: throw .noSuchProcess
            }
        }
        try await WindowControlError.catching { [clock] in
            switch effect {
            case .focusWindow(let windowID, let pid, let sameAppHandoff, let raises):
                try await connection.focus(
                    window(windowID, of: pid), raises: raises, handoffDelay: sameAppHandoff ? settings.policy.focusHandoffDelay : nil, verifying: settings.policy.focusVerification, clock: clock)
            case .activateApplication(let pid): try await connection.activateApplication(currentPID(pid), verifying: settings.policy.focusVerification, clock: clock)
            case .hideApplication(let pid), .performSystemCommand(_, let pid, .hide): try NSRunningApplication.request(currentPID(pid)) { application in application.isHidden || application.hide() }
            case .quitApplication(let pid), .performSystemCommand(_, let pid, .quit): try NSRunningApplication.request(currentPID(pid)) { application in application.terminate() }
            case .warpCursor(let point):
                try WindowServerError.check(CGWarpMouseCursorPosition(point))
                try WindowServerError.check(CGAssociateMouseAndMouseCursorPosition(1))
            case .setWindowAlpha(let windowID, let pid, let ownerConnection, let creationRank, let alpha):
                let target =
                    switch desktop.windows[windowID]?.creationRank {
                    case creationRank?: try window(windowID, of: pid)
                    default: throw WindowServerError.noSuchProcess
                    }
                switch ownerConnection {
                case nil, target.ownerConnection?: try connection.setAlpha(alpha, for: target)
                default: throw WindowServerError.noSuchProcess
                }
            case .performSystemCommand(let windowID, let pid, .fullscreen): try await connection.perform(.toggleFullScreen, on: window(windowID, of: pid))
            case .performSystemCommand(let windowID, let pid, .minimize): try await connection.perform(.minimize, on: window(windowID, of: pid))
            case .performSystemCommand(let windowID, let pid, .minimizeOthers): try await connection.perform(.minimizeAll, on: window(windowID, of: pid))
            case .performSystemCommand(let windowID, let pid, .close): try await connection.perform(.close, on: window(windowID, of: pid), clock: clock)
            case .parkWindow(let windowID, let displayBounds, let requiringSpace):
                _ = try await parkRegistry.park(windowID: window(windowID).id, displayBounds: displayBounds, requiringSpace: requiringSpace)
            case .unparkWindow(let windowID, let spaceID):
                switch try await parkRegistry.unpark(windowID: windowID.rawValue, targetSpaceID: spaceID) {
                case .some: ()
                case nil: throw WindowServerError.absent
                }
            case .flashToast(let title, let subtitle, let displayID):
                let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.clearances() : []
                await hud.flash(
                    title: title, subtitle: subtitle, on: displayID, under: settings.policy, clearance: clearance.first { area in area.displayID == displayID ?? desktop.activeDisplay?.id })
            case .launchTarget, .moveWindowToSpace, .switchNativeSpace, .writeFrames, .persistWorkspaceLayout, .deleteWorkspaceLayout, .reconcileHotKeys: ()
            }
        }
    }

    private func current(_ snapshot: WindowSnapshot, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord {
        switch try connection.window(id: snapshot.id.rawValue, reading: fields) {
        case let record? where snapshot.matches(record) && snapshot.process?.hasExited != true: record
        case .some: throw .noSuchProcess
        case nil: throw .absent
        }
    }

    func move(_ snapshot: WindowSnapshot, to destination: SpaceRecord.ID, settlingWithin timeout: Duration) async throws(WindowServerError) -> WindowRecord {
        let record = try current(snapshot, reading: [.spaces])
        let target = [destination]
        switch record.spaceIDs {
        case let spaces? where spaces == target || spaces == [snapshot.spaceID]:
            let membership = try await connection.move([record], toManagedSpace: destination, settlingWithin: timeout, clock: clock)
            let settled = membership[record.id]
            let observed = try? current(snapshot, reading: [.spaces])
            return switch (settled, observed) {
            case (let membership?, let observed?) where membership == target && observed.ownerConnection == record.ownerConnection && observed.spaceIDs == target: observed
            default: throw .unansweredMayHaveRun
            }
        case nil: throw .unanswered
        default: throw .refused
        }
    }

    // --- [FRAME_WRITES]

    func write(_ requests: [FrameWriteRequest], in desktop: DesktopState, motion: WindowMotion, policy: FrameWritePolicy) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
        @Sendable func apply(
            motion: FrameMotion, excluding gone: Set<CGWindowID> = [], sources: IdentifiedArrayOf<WindowRecord> = [], onSettled: @MainActor (FrameWriteReport) -> Void = { _ in }
        ) async -> FrameWriteReport {
            let (retired, live) = requests.partitioned { request in
                let owner = desktop.windows[.init(rawValue: request.windowID)]
                return !gone.contains(request.windowID) && owner?.pid == request.pid && owner?.process?.hasExited != true
            }
            let failures = Dictionary(retired.map { ($0.windowID, FrameWriteOutcome.failure(.noSuchProcess)) }, uniquingKeysWith: { _, last in last })
            switch failures.first {
            case .some: await onSettled(FrameWriteReport(outcomes: failures))
            case nil: ()
            }
            let targets =
                sources.isEmpty
                ? live
                : live.map { request in
                    switch sources[id: request.windowID] {
                    case let source? where source.ownerConnectionID != nil:
                        FrameWriteRequest(source, to: request.targetFrame, animates: request.animates, mode: request.mode, placement: request.placement)
                    default: request
                    }
                }
            let report =
                targets.isEmpty
                ? FrameWriteReport() : await connection.setFrames(targets, motion: motion, policy: policy, in: desktop.displays, clock: self.clock) { report in await onSettled(report) }
            return FrameWriteReport(outcomes: report.outcomes.merging(failures) { _, refusal in refusal }, restorationFailures: report.restorationFailures)
        }
        let eased: FrameMotion =
            switch motion {
            case .instant: .instant
            case .frame(let timing), .proxy(let timing, _, _): await .system(.eased(over: timing.duration, every: timing.interval))
            }

        @MainActor func animate(
            _ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, sources: IdentifiedArrayOf<WindowRecord>, pending: [HiddenWindow], missing: Set<CGWindowID>
        ) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
            let pictures = await hud.proxy(moves, mode: mode, rendering: rendering, on: connection)
            defer { pictures?.dismiss() }
            var active = moves
            var gone = missing
            var failures: [WindowServerError] = []

            func save() throws(WindowServerError) { try record(pending + active.map(\.window)) }

            func refresh(at progress: Double? = nil) throws(WindowServerError) {
                let listed = try connection.windows(.ids(active.map(\.id)), reading: [])
                let conflicts = active.compactMap { move in move.window.conflict(with: listed[id: move.id]).map { (move.id, $0) } }
                let departed = conflicts.compactMap { id, error in error == .noSuchProcess ? id : nil }
                gone.formUnion(departed)
                active.removeAll { move in gone.contains(move.id) || progress == nil && (listed[id: move.id]?.bounds != move.from || listed[id: move.id]?.alpha != move.window.alpha) }
                hud.removeBorder(for: gone, in: desktop)
                pictures?.advance(to: progress ?? 0, keeping: Set(active.map(\.id)))
                switch progress {
                case .some where !departed.isEmpty: try save()
                default: ()
                }
                switch progress {
                case _ where conflicts.count != departed.count: throw .unanswered
                case let progress? where !active.isEmpty:
                    let pictured = pictures?.presented ?? []
                    let operations = active.compactMap { move -> WindowTransactionOperation? in
                        switch move.id {
                        case let id where pictured.contains(id): listed[id: id]?.alpha == 0 ? nil : .alpha(id, 0)
                        case let id: .transform(id, move.transform(at: Float(progress)))
                        }
                    }
                    try hud.commit(operations, moving: active, at: progress, on: connection)
                default: return
                }
            }

            do throws(WindowServerError) {
                try WindowServerError.checkCancellation()
                try refresh()
                switch active {
                case []: return (await apply(motion: .instant, excluding: gone, sources: sources), [])
                default: try save()
                }
            } catch { return (await apply(motion: .instant, excluding: gone, sources: sources), [error]) }

            pictures?.show()
            let stopped = await eased.steps(clock: clock).first { @MainActor @Sendable progress in
                do throws(WindowServerError) {
                    try WindowServerError.checkCancellation()
                    try refresh(at: progress)
                    return active.isEmpty
                } catch {
                    failures.append(error)
                    return true
                }
            }
            let interrupted = stopped == nil ? WindowServerError.failure(of: WindowServerError.checkCancellation) : nil
            failures += [interrupted].compactMap(\.self)

            func reveal(_ settled: Set<CGWindowID>) {
                switch active.filter({ settled.contains($0.id) }) {
                case []: return
                case let batch:
                    let restored = restore(batch.compactMap { gone.contains($0.id) ? nil : $0.window })
                    gone.formUnion(restored.gone)
                    let released = settled.subtracting(restored.pending.map(\.id))
                    active.removeAll { released.contains($0.id) }
                    failures += [restored.failure, WindowServerError.failure(of: save)].compactMap(\.self)
                    hud.removeBorder(for: gone, in: desktop)
                    pictures?.advance(to: 1, keeping: Set(active.map(\.id)))
                }
            }

            return await withTaskCancellationShield {
                let finalFrame = active.isEmpty ? nil : WindowServerError.failure { () throws(WindowServerError) in try refresh(at: 1) }
                failures += [finalFrame].compactMap(\.self)
                let written = await apply(motion: .instant, excluding: gone, sources: sources) { report in
                    gone.formUnion(report.outcomes.compactMap { id, result in result == .failure(.noSuchProcess) ? id : nil })
                    reveal(Set(report.outcomes.keys))
                }
                reveal(Set(active.map(\.id)))
                let outcomes = written.outcomes.merging(gone.lazy.map { ($0, FrameWriteOutcome.failure(.noSuchProcess)) }) { _, retired in retired }
                return (FrameWriteReport(outcomes: outcomes, restorationFailures: written.restorationFailures), failures)
            }
        }

        switch (motion, eased) {
        case (.proxy(_, let mode, let rendering), .eased):
            do throws(WindowServerError) {
                try WindowServerError.checkCancellation()
                let pending = try WindowServerError.catching { try hidden?.read() ?? [] }
                let unresolved = Set(pending.map(\.id))
                let candidates = requests.reversed().filter { $0.animates && $0.targetFrame.isFiniteNonEmpty && !unresolved.contains($0.windowID) }
                let sources: IdentifiedArrayOf<WindowRecord> = try candidates.isEmpty ? [] : connection.windows(.ids(candidates.map(\.windowID)), reading: [.cornerRadii])
                let resolved = candidates.map { request -> (missing: CGWindowID?, move: WindowMove?) in
                    let id = request.windowID
                    switch (sources[id: id], desktop.windows[.init(rawValue: id)]) {
                    case (let window?, let owner?)
                    where window.ownerPID == request.pid && owner.pid == request.pid && (window.ownerConnectionID == nil || owner.matches(window)) && owner.process?.hasExited != true:
                        let eligible = owner.matches(window) && window.bounds.isFiniteNonEmpty && window.bounds != request.targetFrame && window.alpha > 0 && window.alpha <= 1
                        let process = eligible ? owner.process ?? (try? ProcessInstance(of: window.ownerPID)) : nil
                        let original = HiddenWindow(id: id, pid: window.ownerPID, alpha: window.alpha, process: process, connection: window.ownerConnectionID)
                        let move =
                            eligible && (process != nil || original.connection != nil)
                            ? WindowMove(window: original, from: window.bounds, to: request.targetFrame, cornerRadii: window.cornerRadii ?? desktop.policy.fallbackWindowCornerRadii) : nil
                        return (nil, move)
                    default: return (id, nil)
                    }
                }
                let missing = Set(resolved.compactMap(\.missing))
                return switch resolved.compactMap(\.move) {
                case []: (await apply(motion: .instant, excluding: missing, sources: sources), [])
                case let moves: await animate(moves, mode: mode, rendering: rendering, sources: sources, pending: pending, missing: missing)
                }
            } catch { return (await apply(motion: .instant), [error]) }
        default: return (await apply(motion: eased), [])
        }
    }

    // --- [OVERLAYS]

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState) async {
        await hud.show(overlays, in: desktop, on: connection) { display in await accent(desktop.settings.overlays.accent, on: display) }
    }

    func presentSwitcherActivationFailure(_ failure: WindowControlError, session: UInt64, on displayID: Display.ID?, settings: WindowSettings) async {
        let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.clearances() : []
        await hud.presentSwitcherActivationFailure(failure, session: session, on: displayID, under: settings.policy, clearance: clearance.first { $0.displayID == displayID })
    }

    private func accent(_ source: WindowAccent, on display: Display?) async -> PerceptualColor? {
        switch source {
        case .system: return nil
        case .fixed(let accent): return accent
        case .wallpaper:
            switch await Result(catching: { () async throws(WindowServerError) in try await wallpaper.palette(on: display) }) {
            case .success(let palette): return palette.map { palette in PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(palette.accent.linearRGB)) }
            case .failure(let error) where error[case: \.privacy] != nil && Permission.screenCapture.status() == .notDetermined:
                _ = await Permission.request([.screenCapture])
                return Permission.screenCapture.status() == .granted ? await accent(source, on: display) : nil
            case .failure(let error):
                logger.debug("Wallpaper palette unavailable: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLaunchTarget {
    func launch(fallbackBundleID: String) async throws(ApplicationError) -> ProcessInstance {
        let workspace = NSWorkspace.shared
        let fallback = workspace.urlForApplication(withBundleIdentifier: fallbackBundleID)
        let (named, documents, arguments): (URL?, [URL], [String]) =
            switch self {
            case .appBundle(let bundleID): (workspace.urlForApplication(withBundleIdentifier: bundleID) ?? fallback, [], [])
            case .file(let url): (fallback, [url], [])
            case .url(let url): (fallback, [url], [])
            case .executable(let url, let arguments): (url, [], arguments)
            }
        let application = named ?? documents.first.flatMap(workspace.urlForApplication(toOpen:))
        let kind = try ApplicationError.catching { try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType }
        switch (application, kind) {
        case (let bundle?, .applicationBundle):
            return try await Installation(at: bundle).open(documents: documents, stateRestoration: .restore) { configuration in
                configuration.arguments = arguments
                configuration.activates = false
                configuration.promptsUserIfNeeded = false
                configuration.addsToRecentItems = false
            }.process
        case (let executable?, _):
            switch FilePath(executable) {
            case let path?: return try ApplicationError.catching { try ProcessInstance.spawn(executable: path, arguments: arguments).process }
            case nil: throw .noExecutable
            }
        case (nil, _):
            switch documents.first {
            case let document?:
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                let application = try await ApplicationError.catching { try await workspace.open(document, configuration: configuration) }
                return try RunningApplication(application).process
            case nil: throw .absent
            }
        }
    }
}
