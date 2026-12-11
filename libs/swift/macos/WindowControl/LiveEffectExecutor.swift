internal import AppKit
internal import Applications
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Logging
internal import System
internal import WindowLayout
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    let connection: ServerConnection
    let catalog: WindowCatalog
    let parkRegistry: UnmanagedSpaceRegistry
    let spaceSwitcher: SpaceSwitcher
    let cursor: CursorController
    let accessor: AXWindowAccess
    let batchWriter: FrameBatchWriter
    let capture: CaptureService

    init(stateDirectory: FilePath?, clock: any Clock<Duration>) throws(DomainError<WindowServerReason>) {
        let connection = try ServerConnection()
        let catalog = WindowCatalog(connection: connection)
        let accessor = AXWindowAccess.live(connectionID: connection.sharedConnectionID)
        self.connection = connection
        self.catalog = catalog
        self.parkRegistry = UnmanagedSpaceRegistry(
            connection: connection,
            stateDirectory: stateDirectory,
        )
        self.spaceSwitcher = SpaceSwitcher(connection: connection, catalog: catalog, clock: clock)
        self.cursor = CursorController(connection: connection)
        self.accessor = accessor
        self.batchWriter = FrameBatchWriter(accessor: accessor)
        self.capture = CaptureService(connection: connection, catalog: catalog)
    }
}

struct LiveEffectExecutor: Sendable {
    let session: WindowServerSession
    let hud: HUDPresenter
    let logger: Logger
    let clock: any Clock<Duration>

    func perform(_ effect: DesktopEffect, policy: DesktopPolicy) async {
        do throws(DomainError<WindowServerReason>) {
            switch effect {
                case .writeFrames(let requests):
                    await writeFrames(requests)
                case .focusWindow(let windowID, let pid, let sameAppHandoff):
                    try await FrameWriter.focusWindow(
                        windowID: windowID,
                        pid: pid,
                        accessor: session.accessor,
                        sameAppHandoff: sameAppHandoff,
                        clock: clock,
                    )
                case .warpCursor(let point):
                    try session.cursor.warp(to: point)
                case .setWindowAlpha(let windowID, let alpha):
                    try session.connection.setWindowAlpha(windowID, alpha: alpha)
                case .setWindowTransform(let windowID, let transform):
                    try session.connection.setWindowTransform(windowID, transform: transform)
                case .performSystemCommand(let windowID, let pid, _, let command):
                    try performSystemCommand(command, windowID: windowID, pid: pid)
                case .parkWindow(let windowID, let pid, let originalFrame, let displayBounds, let currentSpaceID):
                    let parked = try session.parkRegistry.park(
                        windowID: windowID,
                        originalFrame: originalFrame,
                        displayBounds: displayBounds,
                        currentSpaceID: currentSpaceID,
                    )
                    if case .offscreenCorner(let origin) = parked.destination {
                        await writeFrames([
                            FrameWriteRequest(
                                windowID: windowID,
                                pid: pid,
                                targetFrame: CGRect(origin: origin, size: originalFrame.size),
                                lane: .park,
                            )
                        ])
                    }
                case .unparkWindow(let windowID, _, let targetSpaceID):
                    _ = try session.parkRegistry.unpark(windowID: windowID, targetSpaceID: targetSpaceID)
                case .switchNativeSpace(let target):
                    try await session.spaceSwitcher.switchToNativeSpace(target)
                case .presentRadialMenu(let state, let pointer, let bounds, let isCenterSelected):
                    await hud.presentRadialMenu(state: state, pointer: pointer, displayBounds: bounds, isCenterSelected: isCenterSelected, policy: policy)
                case .hideRadialMenu:
                    await hud.hideRadialMenu()
                case .presentZonePreview(let snapshot, let cursor):
                    await hud.presentZonePreview(snapshot: snapshot, cursor: cursor)
                case .hideZonePreview:
                    await hud.hideZonePreview()
                case .presentFocusBorder(let target):
                    await hud.presentFocusBorder(target, connection: session.connection)
                case .hideFocusBorder:
                    await hud.hideFocusBorder()
                case .presentStripEdgePeeks(let workspace, let bounds, let otherBounds, let gap):
                    await hud.presentStripEdgePeeks(workspace: workspace, displayBounds: bounds, otherDisplayBounds: otherBounds, gap: gap)
                case .hideStripEdgePeeks:
                    await hud.hideStripEdgePeeks()
                case .presentSwitcher(let switcher):
                    await hud.presentSwitcher(switcher, capture: session.capture)
                case .hideSwitcher:
                    await hud.hideSwitcher()
                case .presentZoneEditor(let editState):
                    await hud.presentZoneEditor(editState)
                case .hideZoneEditor:
                    await hud.hideZoneEditor()
                case .flashToast(let title, let subtitle, let displayID, let duration):
                    await hud.presentFlashToast(title: title, subtitle: subtitle, displayID: displayID, duration: duration)
                case .launchTarget(let target, let bundleID):
                    await Self.launch(target, fallbackBundleID: bundleID, logger: logger)
                case .syncWindowNotifications(let windowIDs):
                    session.connection.setObservedWindows(windowIDs)
                case .persistWorkspaceLayout, .deleteWorkspaceLayout, .scheduleStashReveal, .cancelStashReveal:
                    break
            }
        } catch {
            logger.error("Desktop effect failed: \(error)")
        }
    }

    private func writeFrames(_ requests: [FrameWriteRequest]) async {
        guard !requests.isEmpty else { return }
        session.batchWriter.enqueue(requests)
        let report = await session.batchWriter.flush()
        for (windowID, error) in report.failures {
            logger.error("Frame write failed for window \(windowID): \(error)")
        }
    }

    private func performSystemCommand(_ command: SystemWindowCommand, windowID: CGWindowID, pid: pid_t) throws(DomainError<WindowServerReason>) {
        let action: SystemWindowAction? =
            switch command {
                case .hide, .quit: nil
                case .fullscreen: .enterFullScreen
                case .minimize: .minimize
                case .minimizeOthers: .minimizeAll
                case .close: .close
            }
        switch (command, action) {
            case (.hide, _): _ = NSRunningApplication(processIdentifier: pid)?.hide()
            case (.quit, _): _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            case (_, let action?):
                try FrameWriter.invokeSystemTilingMenu(action, windowID: windowID, pid: pid, accessor: session.accessor)
            case (_, nil): break
        }
    }

    static func launch(_ target: WorkspaceLaunchTarget, fallbackBundleID: String, logger: Logger) async {
        switch target {
            case .appBundle(let bundleID):
                await launchBundle(bundleID.isEmpty ? fallbackBundleID : bundleID, documents: [], arguments: [], logger: logger)
            case .file(let path):
                let fileURL = URL(filePath: path)
                if fallbackBundleID.isEmpty {
                    await MainActor.run {
                        _ = NSWorkspace.shared.open(fileURL)
                    }
                } else {
                    await launchBundle(fallbackBundleID, documents: [fileURL], arguments: [], logger: logger)
                }
            case .url(let urlString):
                guard let url = URL(string: urlString) else { return }
                await MainActor.run {
                    _ = NSWorkspace.shared.open(url)
                }
            case .executable(let path, let arguments):
                await launchExecutable(at: path, arguments: arguments, logger: logger)
        }
    }

    private static func launchExecutable(at path: String, arguments: [String], logger: Logger) async {
        let executableURL = URL(filePath: path)
        guard executableURL.pathExtension.lowercased() != "app" else {
            await openApplicationBundle(at: executableURL, documents: [], arguments: arguments, label: path, logger: logger)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.activates = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: executableURL, configuration: configuration)
        } catch {
            logger.error("Failed to launch executable \(path): \(error)")
        }
    }

    private static func launchBundle(_ bundleID: String, documents: [URL], arguments: [String], logger: Logger) async {
        guard !bundleID.isEmpty, let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            logger.error("Application bundle \(bundleID) not found")
            return
        }
        await openApplicationBundle(at: bundleURL, documents: documents, arguments: arguments, label: bundleID, logger: logger)
    }

    private static func openApplicationBundle(
        at bundleURL: URL,
        documents: [URL],
        arguments: [String],
        label: String,
        logger: Logger,
    ) async {
        do throws(DomainError<ApplicationReason>) {
            let installation = try Installation(at: bundleURL)
            _ = try await ApplicationLaunch.open(
                installation,
                documents: documents,
            ) { configuration in
                configuration.arguments = arguments
            }
        } catch {
            logger.error("Failed to launch \(label): \(error)")
        }
    }
}
