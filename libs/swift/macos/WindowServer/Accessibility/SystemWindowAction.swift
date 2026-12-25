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
    public func perform(_ action: SystemWindowAction, on window: WindowRecord) async throws(WindowServerError) {
        let target = try currentWindow(matching: window)
        try await windowAccess.perform(pid: target.ownerPID, priority: .medium) { [windowAccess] () throws(WindowServerError) in
            try windowAccess.performSystemMenuAction(action, target.id, target.ownerPID)
        }
    }
}
