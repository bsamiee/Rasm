internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Errors
internal import Foundation
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowLayout
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    // --- [STATE]

    let connection: ServerConnection
    let parkRegistry: UnmanagedSpaceRegistry
    private let accessor: AXWindowAccess
    private let frames: FrameWriter
    private let hud: HUDPresenter
    private let clock: any Clock<Duration>

    init(stateDirectory: FilePath?, hud: HUDPresenter, clock: any Clock<Duration>) throws(DomainError<WindowServerReason>) {
        connection = try ServerConnection()
        accessor = .live(connectionID: connection.sharedConnectionID)
        parkRegistry = UnmanagedSpaceRegistry(client: .live(connection, accessor: accessor), stateDirectory: stateDirectory)
        frames = FrameWriter(accessor: accessor)
        self.hud = hud
        self.clock = clock
        _ = try parkRegistry.recoverPendingJournal()
    }

    // --- [EFFECTS]

    func perform(_ effect: DesktopEffect, policy: DesktopPolicy) async throws(DomainError<ControlReason>) {
        try await DomainError<ControlReason>.catching {
            switch effect {
            case .writeFrames(let requests): try await write(requests)
            case .focusWindow(let windowID, let pid, let sameAppHandoff): try await frames.focus(windowID: windowID.rawValue, pid: pid, handoff: sameAppHandoff ? .milliseconds(12) : nil, clock: clock)
            case .warpCursor(let point): try CursorController(connection: connection).warp(to: point)
            case .setWindowAlpha(let windowID, let alpha): try connection.performTransaction([.alpha(windowID.rawValue, alpha)])
            case .setWindowTransform(let windowID, let transform): try connection.performTransaction([.transform(windowID.rawValue, transform)])
            case .performSystemCommand(_, let pid, .hide): _ = NSRunningApplication(processIdentifier: pid)?.hide()
            case .performSystemCommand(_, let pid, .quit): _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            case .performSystemCommand(let windowID, let pid, .fullscreen): try await perform(.enterFullScreen, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .minimize): try await perform(.minimize, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .minimizeOthers): try await perform(.minimizeAll, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .close): try await perform(.close, on: windowID, pid: pid)
            case .parkWindow(let windowID, let pid, let frame, let displayBounds, let spaceID):
                switch try parkRegistry.park(windowID: windowID.rawValue, originalFrame: frame, displayBounds: displayBounds, currentSpaceID: spaceID?.rawValue).placement {
                case .offscreen(let hidden): try await write([FrameWriteRequest(windowID: windowID.rawValue, pid: pid, targetFrame: hidden, lane: .park)])
                case .space: ()
                }
            case .unparkWindow(let windowID, let spaceID): _ = try parkRegistry.unpark(windowID: windowID.rawValue, targetSpaceID: spaceID?.rawValue)
            case .switchNativeSpace(let target): try connection.switchSpace(to: target)
            case .presentRadialMenu, .hideRadialMenu, .presentZonePreview, .hideZonePreview, .presentFocusBorder, .hideFocusBorder, .presentStripEdgePeeks, .hideStripEdgePeeks, .presentSwitcher,
                .hideSwitcher, .presentZoneEditor, .hideZoneEditor, .flashToast:
                try await hud.perform(effect, policy: policy, connection: connection)
            case .launchTarget(let target, let bundleID): try await target.launch(fallbackBundleID: bundleID)
            case .syncWindowNotifications(let windowIDs): connection.setObservedWindows(windowIDs.lazy.map(\.rawValue))
            case .persistWorkspaceLayout, .deleteWorkspaceLayout, .scheduleStashReveal, .cancelStashReveal: ()
            }
        }
    }

    private func perform(_ action: SystemWindowAction, on windowID: WindowSnapshot.ID, pid: pid_t) async throws(DomainError<WindowServerReason>) {
        try await accessor.perform(pid: pid, priority: .medium) { [accessor] () throws(DomainError<WindowServerReason>) in try accessor.performSystemMenuAction(action, windowID.rawValue, pid) }
    }

    private func write(_ requests: [FrameWriteRequest]) async throws(DomainError<WindowServerReason>) {
        frames.enqueue(requests.span)
        switch await frames.flush().values.compactMap(\.failure) {
        case []: ()
        case let failures: throw .init(subject: "frame writes", reason: .attempts(failures))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLaunchTarget {
    fileprivate func launch(fallbackBundleID: String) async throws(DomainError<ApplicationReason>) {
        let workspace = NSWorkspace.shared
        let fallback = workspace.urlForApplication(withBundleIdentifier: fallbackBundleID)
        let (named, documents, arguments): (URL?, [URL], [String]) =
            switch self {
            case .appBundle(let bundleID): (workspace.urlForApplication(withBundleIdentifier: bundleID) ?? fallback, [], [])
            case .file(let url): (fallback, [url], [])
            case .url(let url): (nil, [url], [])
            case .executable(let url, let arguments): (url, [], arguments)
            }
        let application = named ?? documents.first.flatMap(workspace.urlForApplication(toOpen:))
        let kind = try DomainError<ApplicationReason>.catching(subject: application?.path(percentEncoded: false)) {
            try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType
        }
        switch (application, kind) {
        case (let bundle?, .applicationBundle): _ = try await Installation(at: bundle).open(documents: documents) { configuration in configuration.arguments = arguments }
        case (let executable?, _):
            let configuration = NSWorkspace.OpenConfiguration()
            (configuration.activates, configuration.arguments) = (false, arguments)
            _ = try await DomainError<ApplicationReason>.catching(subject: executable.path(percentEncoded: false)) { try await workspace.openApplication(at: executable, configuration: configuration) }
        case (nil, _): throw .init(subject: fallbackBundleID, reason: .absent)
        }
    }
}
