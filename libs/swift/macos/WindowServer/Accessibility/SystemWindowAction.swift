internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SystemWindowAction: CaseIterable, Hashable, Sendable {
    enum Direct {
        case attribute(NSAccessibility.Attribute, Bool)
        case button(NSAccessibility.Attribute)

        func perform(on element: AXUIElement, timing timed: (AXUIElement) -> AXUIElement) -> AXError {
            switch self {
            case .attribute(let attribute, let enabled): return element.writeAttribute(attribute, value: enabled as NSNumber)
            case .button(let button):
                let read = element.attributes([button])
                let missing: AXError =
                    switch read.observations[button] {
                    case .refused(let refusal)?: refusal
                    case .unanswered?: .cannotComplete
                    case .value?, .malformed?, nil: .noValue
                    }
                return read.elements(button).first.map(timed)?.performAction(.press) ?? missing
            }
        }
    }

    case enterFullScreen, exitFullScreen, minimize, unminimize, minimizeAll, close, zoom
    case fill, center, returnToPreviousSize
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeftQuarter, topRightQuarter, bottomLeftQuarter, bottomRightQuarter

    var route: (direct: Direct?, selector: Selector?) {
        switch self {
        case .enterFullScreen: (.attribute(.fullScreen, true), #selector(NSWindow.toggleFullScreen(_:)))
        case .exitFullScreen: (.attribute(.fullScreen, false), nil)
        case .minimize: (.attribute(.minimized, true), #selector(NSWindow.performMiniaturize(_:)))
        case .unminimize: (.attribute(.minimized, false), #selector(NSWindow.deminiaturize(_:)))
        case .close: (.button(.closeButton), #selector(NSWindow.performClose(_:)))
        case .zoom: (.button(.zoomButton), #selector(NSWindow.performZoom(_:)))
        case .minimizeAll: (nil, #selector(NSApplication.miniaturizeAll(_:)))
        case .fill: (nil, #selector(NSWindow._zoomFill(_:)))
        case .center: (nil, #selector(NSWindow._zoomCenter(_:)))
        case .leftHalf: (nil, #selector(NSWindow._zoomLeft(_:)))
        case .rightHalf: (nil, #selector(NSWindow._zoomRight(_:)))
        case .topHalf: (nil, #selector(NSWindow._zoomTop(_:)))
        case .bottomHalf: (nil, #selector(NSWindow._zoomBottom(_:)))
        case .topLeftQuarter: (nil, #selector(NSWindow._zoomTopLeft(_:)))
        case .topRightQuarter: (nil, #selector(NSWindow._zoomTopRight(_:)))
        case .bottomLeftQuarter: (nil, #selector(NSWindow._zoomBottomLeft(_:)))
        case .bottomRightQuarter: (nil, #selector(NSWindow._zoomBottomRight(_:)))
        case .returnToPreviousSize: (nil, #selector(NSWindow._zoomUndo(_:)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func perform(
        _ action: SystemWindowAction, on window: WindowRecord, verifying verification: FocusVerification = FocusVerification(timeout: .seconds(3), interval: .milliseconds(100)),
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let target = try currentWindow(matching: window)
        switch action == .close ? await closeButton(of: target) : nil {
        case (isEnabled: false, isFullScreen: true)?:
            try await send(.exitFullScreen, to: target)
            try await verification.confirm(clock: clock) { [self] _ in await closeButton(of: target)?.isEnabled == true }
        case .some, nil: ()
        }
        try await send(action, to: target)
    }

    private func send(_ action: SystemWindowAction, to target: WindowRecord) async throws(WindowServerError) {
        try await windowAccess.perform(pid: target.ownerPID, priority: .medium) { [windowAccess] () throws(WindowServerError) in
            try windowAccess.performSystemMenuAction(action, target.id, target.ownerPID)
        }
    }

    private func closeButton(of target: WindowRecord) async -> (isEnabled: Bool, isFullScreen: Bool)? {
        let read = await Result { () async throws(WindowServerError) -> (isEnabled: Bool, isFullScreen: Bool)? in
            let worker = try accessibility.worker(for: target.ownerPID)
            return try await worker.perform(priority: .medium) { () throws(WindowServerError) -> (isEnabled: Bool, isFullScreen: Bool)? in
                let window = try worker.application.windows().first { window in worker.timed(window).drawingWindowID == target.id }
                let button = try window?.elements(.closeButton).first.map(worker.timed)
                let (enabled, fullScreen) = (try button?.value(.enabled), try window?.value(.fullScreen))
                return button.map { _ in (enabled != .bool(value: false), fullScreen == .bool(value: true)) }
            }
        }
        return switch read {
        case .success(let button): button
        case .failure: nil
        }
    }
}
