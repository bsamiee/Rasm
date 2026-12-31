internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum SystemWindowAction: CaseIterable, Hashable, Sendable {
    private enum Direct {
        case attribute(NSAccessibility.Attribute, Bool)
        case toggle(NSAccessibility.Attribute)
        case button(NSAccessibility.Attribute)

        func perform(on window: AXUIElement, through worker: ProcessRequests) throws(AccessibilityError) {
            switch self {
            case .attribute(let attribute, let enabled): try window.set(attribute, to: .bool(value: enabled))
            case .toggle(let attribute): try window.set(attribute, to: .bool(value: !window.value(attribute).required(or: .absent).flag.required()))
            case .button(let attribute):
                let button = try window.element(attribute).required(or: .absent)
                try button.requireReceiver(worker.pid)
                try button.perform(.press)
            }
        }
    }

    case enterFullScreen, exitFullScreen, toggleFullScreen, minimize, unminimize, minimizeAll, close, zoom
    case fill, center, returnToPreviousSize
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeftQuarter, topRightQuarter, bottomLeftQuarter, bottomRightQuarter

    private var route: (direct: Direct?, selector: Selector) {
        switch self {
        case .enterFullScreen, .exitFullScreen: (.attribute(.fullScreen, self == .enterFullScreen), #selector(NSWindow.toggleFullScreen(_:)))
        case .toggleFullScreen: (.toggle(.fullScreen), #selector(NSWindow.toggleFullScreen(_:)))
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

    func perform(on element: AXUIElement, windowID: CGWindowID?, through worker: ProcessRequests, menuDepth: Int) throws(AccessibilityError) {
        let route = route
        do throws(AccessibilityError) { try route.direct.required(or: .absent).perform(on: element, through: worker) } catch where error.isAbsent && error.cause != .missing {
            let application = windowID.map { _ in worker.application } ?? element
            let bar = try application.element(.menuBar).required(or: .absent)
            let item = try menuItem(NSStringFromSelector(route.selector), under: [bar], visited: [bar], depth: menuDepth, through: worker)
            switch route.direct {
            case .attribute(.fullScreen, let requested)? where try element.value(.fullScreen).required(or: .absent).flag.required() == requested: return
            default:
                let focused = try windowID.map { _ throws(AccessibilityError) in try application.element(.focusedWindow)?.associatedWindow(for: worker.pid) }.flatMap(\.self)
                try AccessibilityError.require(self == .minimizeAll ? windowID == nil : focused == windowID && windowID != nil, .absent)
                try item.requireReceiver(worker.pid)
                try item.perform(.press)
            }
        }
    }

    private func menuItem(
        _ identifier: String, under level: OrderedSet<AXUIElement>, visited: OrderedSet<AXUIElement>, depth: Int, through worker: ProcessRequests
    ) throws(AccessibilityError) -> AXUIElement {
        let read = try worker.visit(level.elements) { node throws(AccessibilityError) in
            try node.requireReceiver(worker.pid)
            let attributes = try node.attributes([.identifier, .children]).answered()
            return (node, try attributes.value(.identifier)?.text, attributes)
        }
        switch read.first(where: { $0.1 == identifier }) {
        case let match?: return match.0
        case nil:
            let children = OrderedSet(try read.map { entry throws(AccessibilityError) in try entry.2.elements(.children) }.joined()).subtracting(visited)
            try AccessibilityError.require(!children.isEmpty, .absent)
            try AccessibilityError.require(depth > 0, .incomplete(.depth))
            return try menuItem(identifier, under: children, visited: visited.union(children), depth: depth - 1, through: worker)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    fileprivate func requireReceiver(_ pid: pid_t) throws(AccessibilityError) { try AccessibilityError.require((actualProcess ?? process) == pid, .incomplete(.unavailable)) }
}

extension ServerConnection {
    public func perform(
        _ action: SystemWindowAction, on window: WindowRecord, verifying verification: FocusVerification = FocusVerification(timeout: .seconds(3), interval: .milliseconds(100)),
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let target = try currentWindow(matching: window)
        let access = try windowAccess.incumbent(for: target.ownerPID)
        func send(_ action: SystemWindowAction) async throws(WindowServerError) {
            try await access.perform(pid: target.ownerPID, priority: .medium, call: .action) { () throws(WindowServerError) in
                _ = try self.currentWindow(matching: target)
                try access.send(.system(action), target.id, target.ownerPID)
            }
        }
        switch action {
        case .close where try await access.closeButton(of: target).map({ $0.isEnabled == false && $0.isFullScreen }) == true:
            try await send(.exitFullScreen)
            do throws(WindowServerError) {
                try await verification.confirm(clock: clock) { timeout async throws(WindowServerError) in try await access.closeButton(of: target, timeout: timeout)?.isEnabled == true }
                try await send(action)
            } catch { throw error.afterSubmission }
        default: try await send(action)
        }
    }
}

extension WindowAccess {
    fileprivate func closeButton(of target: WindowRecord, timeout: Duration? = nil) async throws(WindowServerError) -> (isEnabled: Bool?, isFullScreen: Bool)? {
        try await perform(pid: target.ownerPID, priority: .medium, timeout: timeout) { [self] () throws(WindowServerError) in
            let worker = try workers?(target.ownerPID)
            return try WindowServerError.catching {
                try worker.flatMap { worker throws(AccessibilityError) in
                    try processes?.windows(through: worker).read(target.id) { window throws(AccessibilityError) -> (isEnabled: Bool?, isFullScreen: Bool)? in
                        let read = try window.attributes([.fullScreen, .closeButton]).answered()
                        return try read.element(.closeButton).map { button throws(AccessibilityError) in
                            try button.requireReceiver(worker.pid)
                            return (isEnabled: try button.value(.enabled)?.flag.required(), isFullScreen: try read.value(.fullScreen)?.flag.required() == true)
                        }
                    }.flatMap(\.self)
                }
            }
        }
    }
}
