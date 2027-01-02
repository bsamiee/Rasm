internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Clocks
internal import Color
internal import Concurrency
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Imaging
internal import Interface
internal import Privacy
internal import Processes
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    let connection: ServerConnection
    let controlRoles: Set<NSAccessibility.Role>
    let wallpaper: WallpaperPaletteService
    let unmanagedSpaces: UnmanagedSpaceRegistry
    let hud: HUDPresenter
    let clock: AnyClock<Duration>
    let alphas: WindowAlphaJournal
    private let menuBar: MenuBarClearanceMonitor
    private let requestingScreenCapture: Bool
    let logger = Logger(subsystem: String(reflecting: WindowController.self), category: "Session")

    init(
        stateDirectory: FilePath?, hud: HUDPresenter, settings: WindowSettings, server: WindowController.ServerPolicy, requestingScreenCapture: Bool, clock: AnyClock<Duration>
    ) async throws(WindowServerError) {
        connection = try ServerConnection(accessibility: server.accessibility, windows: server.windows)
        controlRoles = server.controlRoles
        unmanagedSpaces = UnmanagedSpaceRegistry(
            connection: connection, policy: server.hiddenWindows, framePolicy: settings.policy.frameWrite, settlingWithin: settings.policy.spaceSwitchTimeout,
            journalURL: stateDirectory?.appending("spaces-journal.json").url)
        wallpaper = WallpaperPaletteService(capture: CaptureService(connection: connection))
        menuBar = MenuBarClearanceMonitor(connection: connection, messagingTimeout: server.menuBarMessagingTimeout, maximumStatusItemWidthFraction: server.maximumStatusItemWidthFraction)
        alphas = WindowAlphaJournal(at: stateDirectory?.appending("hidden-windows.json"), on: connection)
        (self.hud, self.clock, self.requestingScreenCapture) = (hud, clock, requestingScreenCapture)
        let recovery = await WindowServerError.failure { () async throws(WindowServerError) in _ = try await unmanagedSpaces.recoverPendingJournal() }
        let (failures, pending) = [recovery, WindowServerError.failure(of: alphas.restore)].compactMap(\.self).partitioned { failure in failure.is(\.recoveryPending) }
        pending.forEach { failure in logger.warning("Windows remain pending recovery: \(String(describing: failure), privacy: .public)") }
        do throws(WindowServerError) {
            try WindowServerError(failures)?.raise()
            try WindowServerError.checkCancellation()
            try await hud.configure(settings.overlays, settlingWithin: settings.policy.spaceSwitchTimeout)
            try WindowServerError.checkCancellation()
        } catch {
            throw await withTaskCancellationShield {
                await hud.shutdown()
                return await close(after: error) ?? error
            }
        }
    }

    // --- [IDENTITY]

    static func isLiving(_ process: ProcessInstance?) throws(WindowServerError) -> Bool {
        let process = try WindowServerError.require(process, or: .unanswered)
        do throws(Errno) { return try process.presence() == .running } catch { throw .system(error) }
    }

    func current(_ snapshot: WindowSnapshot, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord {
        try Self.confirm(snapshot, in: connection.window(id: snapshot.id.rawValue, reading: fields))
    }

    static func confirm(_ snapshot: WindowSnapshot, in record: WindowRecord?) throws(WindowServerError) -> WindowRecord {
        try WindowServerError.require(snapshot.hasIdentity, .unanswered)
        let record = try WindowServerError.require(record, or: .absent)
        try WindowServerError.require(record.ownerConnection != 0, .unanswered)
        try WindowServerError.require(snapshot.matches(record), .noSuchProcess)
        try WindowServerError.require(isLiving(snapshot.process), .noSuchProcess)
        return record
    }

    func pointed(_ window: WindowSnapshot, at point: CGPoint) throws(WindowServerError) -> WindowRecord? {
        let hit = try connection.window(at: point, reading: [])
        let selected = try current(window)
        return hit?.acceptsPointerInput == true && hit?.sameOwner(as: selected) == true ? selected : nil
    }

    static func source(of record: WindowRecord) throws(WindowServerError) -> SpaceRecord.ID {
        let spaces = try WindowServerError.require(record.spaceIDs.flatMap { spaces in spaces.contains(0) ? nil : spaces }, or: .unanswered)
        return try WindowServerError.require(spaces.count == 1 ? spaces.first : nil, or: .refused)
    }

    // --- [EFFECTS]

    var operations: WindowController.Operations {
        WindowController.Operations(
            write: write,
            activate: { target, display, timeout throws(WindowServerError) in
                let switched = try await connection.switchSpace(to: target, settlingWithin: timeout, on: display, clock: clock)
                return (switched, await connection.spaceLayout)
            }, launch: { target, bundleID throws(ApplicationError) in try await target.launch(fallbackBundleID: bundleID) }, perform: perform,
            hover: { window, front throws(WindowControlError) in try await WindowControlError.catching { try await connection.isHovering(window, from: front) } },
            hit: { point, desktop throws(WindowControlError) in try await WindowControlError.catching { try await hit(at: point, in: desktop) } }, isCurrent: \.isCurrentAttachment, read: current,
            move: { record, source, destination, timeout throws(WindowServerError) in
                try await connection.changeSpaceMembership(of: [record], by: .managed(destination, from: source), settlingWithin: timeout, clock: clock)
            }, topology: { () throws(WindowServerError) in (await connection.spaceLayout, connection.managedDisplays()) },
            submit: { command, record throws(WindowServerError) in
                let action = try WindowServerError.require(WindowCommand.system(command).descriptor.nativeAction, or: .refused)
                try await connection.perform(action, on: record, clock: clock)
            })
    }

    func focus(
        _ window: WindowRecord, raises: Bool, isHandoff: Bool, under policy: DesktopPolicy, within limit: Duration? = nil, whileCurrent isCurrent: @escaping @Sendable () -> Bool
    ) async throws(WindowServerError) {
        try await connection.focus(
            window, raises: raises, handoffDelay: isHandoff ? policy.focusHandoffDelay : nil, notClicking: policy.clickFocusExclusions,
            verifying: FocusVerification(timeout: limit ?? policy.focusVerificationTimeout, interval: policy.focusVerificationInterval), clock: clock, whileCurrent: isCurrent)
    }

    private func perform(_ effect: DesktopEffect, in desktop: DesktopState, whileCurrent isCurrent: @escaping @Sendable () -> Bool) async throws(WindowControlError) {
        do {
            let (policy, overlays) = (desktop.settings.policy, desktop.settings.overlays)
            func window(_ selected: WindowSnapshot) throws(WindowServerError) -> WindowRecord {
                try WindowServerError.require(desktop.current(selected) != nil, .noSuchProcess)
                return try current(selected)
            }
            switch effect {
            case .focusWindow(let selected, let isHandoff, let raises): try await focus(window(selected), raises: raises, isHandoff: isHandoff, under: policy, whileCurrent: isCurrent)
            case .activateApplication(let application):
                try application.requireLive()
                try await connection.activateApplication(application.process, verifying: policy.focusVerification, clock: clock)
            case .hideApplication(let application): try await Self.request(.hide, of: application, whileCurrent: isCurrent)
            case .quitApplication(let application): try await Self.request(.quit, of: application, whileCurrent: isCurrent)
            case .warpCursor(let point): try DesktopCursor.warp(to: point)
            case .setWindowAlpha(let selected, let alpha): try connection.setAlpha(alpha, for: window(selected))
            case .performSystemCommand(let selected, let command):
                let target = try window(selected)
                switch WindowCommand.system(command).descriptor.nativeAction {
                case .tile(let layout)?:
                    try await focus(target, raises: true, isHandoff: desktop.frontmostPID != selected.pid, under: policy, whileCurrent: isCurrent)
                    try await connection.perform(.tile(layout), on: window(selected), verifying: policy.focusVerification, clock: clock)
                case let action?: try await connection.perform(action, on: target, verifying: policy.focusVerification, clock: clock)
                case nil: try await Self.request(command, of: RunningApplication(WindowServerError.require(selected.process, or: .unanswered)), whileCurrent: isCurrent)
                }
            case .hideWindow(let selected, let displayBounds, let requiringSpace):
                _ = try await unmanagedSpaces.hide(windowID: window(selected).id, displayBounds: displayBounds, requiringSpace: requiringSpace)
            case .restoreWindow(let selected, let spaceID): _ = try await WindowServerError.require(unmanagedSpaces.restore(windowID: window(selected).id, targetSpaceID: spaceID), or: .absent)
            case .showNotice(let title, let subtitle, let displayID):
                let clearances = await clearances(under: overlays)
                try WindowServerError.require(isCurrent(), .cancelled)
                await hud.showNotice(title: title, subtitle: subtitle, on: displayID ?? desktop.activeDisplay?.id, in: desktop, clearances: clearances)
            case .launchTarget, .moveWindowToSpace, .moveToSpace, .switchNativeSpace, .writeFrames, .persistWorkspaceLayout, .deleteWorkspaceLayout, .reconcileHotKeys: throw WindowServerError.refused
            }
        } catch { throw WindowControlError(classifying: error) }
    }

    @MainActor private static func request(_ command: SystemWindowCommand, of application: RunningApplication, whileCurrent isCurrent: @Sendable () -> Bool) throws(ApplicationError) {
        try ApplicationError.require(isCurrent(), .cancelled)
        switch command {
        case .hide: try application.setHidden(true)
        case .quit: try application.requestTermination()
        case .close, .fullscreen, .minimize, .minimizeOthers, .unminimize, .tile: throw .refused
        }
    }

    private func write(_ requests: [FrameWriteRequest], in desktop: DesktopState, motion: WindowMotion, policy: FrameWritePolicy) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
        let writer = FrameBatch(requests: requests, desktop: desktop, policy: policy, session: self)
        switch motion {
        case .instant: return (await writer.write(motion: .instant), [])
        case .frame(let timing): return (await writer.write(motion: timing.frames), [])
        case .proxy(let timing, let mode, let rendering):
            let eased = await timing.frames
            do throws(WindowServerError) {
                try WindowServerError.checkCancellation()
                let hasDuration = timing.duration > .zero && timing.interval.map { $0 > .zero } != false
                let animates = hasDuration && eased != .instant && requests.contains(where: \.animates)
                let pending: [HiddenWindowRecord] = animates ? try alphas.pending() : []
                let unresolved = Set(pending.lazy.map(\.id))
                let moves = animates ? try writer.moves(excluding: unresolved) : []
                let pictures = moves.isEmpty ? nil : await hud.proxy(moves, mode: mode, rendering: rendering, on: connection, displays: desktop.displays)
                return moves.isEmpty ? (await writer.write(motion: .instant), []) : await WindowAnimation(of: moves, showing: pictures, pending: pending, for: writer).run(eased)
            } catch { return (await writer.write(motion: .instant), [error]) }
        }
    }

    // --- [OVERLAYS]

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState) async {
        await hud.show(overlays, in: desktop, on: connection) { display in await accent(desktop.settings.overlays.accent, on: display) }
    }

    func presentSwitcherActivationFailure(_ failure: WindowControlError?, from panel: SwitcherState?, in desktop: DesktopState) async {
        await hud.presentSwitcherActivationFailure(failure, from: panel, in: desktop, clearances: await clearances(under: desktop.settings.overlays))
    }

    private func clearances(under overlays: WindowSettings.Overlays) async -> Result<[MenuBarClearance], WindowServerError>? {
        overlays.avoidsOccupiedMenuBar ? await Result { () async throws(WindowServerError) in try await menuBar.clearances() } : nil
    }

    private func accent(_ source: WindowAccent, on display: Display?) async -> PerceptualColor? {
        switch source {
        case .system: return nil
        case .fixed(let accent): return accent
        case .wallpaper:
            let isCurrent: @Sendable () -> Bool = { !Task.isCancelled && display?.isRetired != true }
            do throws(WindowServerError) {
                try WindowServerError.require(isCurrent(), .cancelled)
                let palette = try await palette(on: display, whileCurrent: isCurrent)
                try WindowServerError.require(isCurrent(), .cancelled)
                return palette?.accent.color
            } catch .cancelled { return nil } catch {
                logger.debug("Wallpaper palette unavailable: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    private func palette(on display: Display?, whileCurrent isCurrent: () -> Bool) async throws(WindowServerError) -> ImagePalette? {
        do throws(WindowServerError) { return try await wallpaper.palette(on: display) } catch .privacy(.notDetermined) where requestingScreenCapture {
            try WindowServerError.require(isCurrent(), .cancelled)
            try await Permission.request([.screenCapture]).first.map(WindowServerError.privacy)?.raise()
            try WindowServerError.require(isCurrent(), .cancelled)
            return try await wallpaper.palette(on: display)
        }
    }

    func close(after startupFailure: WindowServerError? = nil) async -> WindowServerError? {
        let release = await WindowServerError.failure { () async throws(WindowServerError) in try await unmanagedSpaces.shutdown() }
        let restoration = startupFailure == nil ? WindowServerError.failure(of: alphas.restore) : nil
        await connection.finish()
        return WindowServerError([startupFailure, release, restoration])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLaunchTarget {
    func launch(fallbackBundleID: String) async throws(ApplicationError) -> ProcessInstance {
        @MainActor func configure(_ configuration: NSWorkspace.OpenConfiguration) {
            (configuration.activates, configuration.promptsUserIfNeeded, configuration.addsToRecentItems) = (false, false, false)
            configuration.allowsRunningApplicationSubstitution = false
        }
        try ApplicationError.checkCancellation()
        func open(_ application: Installation, _ documents: [URL] = [], passing arguments: [String] = []) async throws(ApplicationError) -> ProcessInstance {
            try await application.open(documents: documents, stateRestoration: .restore) { configuration in
                configure(configuration)
                configuration.arguments = arguments
            }.process
        }
        switch self {
        case .appBundle(let bundleID):
            switch try await Installation.read(bundleIdentifier: bundleID) {
            case let preferred?: return try await open(preferred)
            case nil: return try await open(ApplicationError.require(Installation.read(bundleIdentifier: fallbackBundleID), or: .absent))
            }
        case .file(let url), .url(let url):
            switch try await Installation.read(bundleIdentifier: fallbackBundleID) {
            case let selected?: return try await open(selected, [url])
            case nil: return try await Installation.open(url, configure: configure).process
            }
        case .executable(let url, let arguments):
            let resources = try ApplicationError.catching { try url.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]) }
            let isBundle = resources.contentType?.conforms(to: .applicationBundle) == true
            let path = try ApplicationError.require(FilePath(url), or: .noExecutable)
            try ApplicationError.checkCancellation()
            return try await isBundle
                ? open(Installation.read(at: url), passing: arguments) : ApplicationError.catching(ProcessInstance.spawn(executable: path, arguments: arguments).process, as: ApplicationError.system)
        }
    }
}
