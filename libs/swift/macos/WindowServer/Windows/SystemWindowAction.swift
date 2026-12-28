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

        func perform(on window: AXUIElement) throws(AccessibilityError) {
            switch self {
            case .attribute(let attribute, let enabled): try window.set(attribute, to: .bool(value: enabled))
            case .toggle(let attribute):
                switch try window.value(attribute)?.requiredFlag() {
                case let enabled?: try window.set(attribute, to: .bool(value: !enabled))
                case nil: throw .absent
                }
            case .button(let attribute):
                switch try window.element(attribute) {
                case let button?: try button.perform(.press)
                case nil: throw .absent
                }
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
        do throws(AccessibilityError) {
            switch route.direct {
            case let direct?:
                try direct.perform(on: element)
                return
            case nil: break
            }
        } catch where error.isAbsent && error.cause != .missing {}
        let application = windowID.map { _ in worker.application } ?? element
        let roots: OrderedSet<AXUIElement> =
            switch try application.element(.menuBar) {
            case let bar?: [bar]
            case nil: throw AccessibilityError.absent
            }
        let item = try menuItem(NSStringFromSelector(route.selector), under: roots, visited: roots, depth: menuDepth, through: worker)
        switch route.direct {
        case .attribute(.fullScreen, let requested)?:
            switch try element.value(.fullScreen)?.requiredFlag() {
            case requested?: return
            case nil: throw .absent
            case .some: break
            }
        default: break
        }
        switch (self, windowID) {
        case (.minimizeAll, nil): break
        case (_, let id?) where try application.element(.focusedWindow)?.associatedWindow(for: worker.pid) == id: break
        default: throw .absent
        }
        try item.perform(.press)
    }

    private func menuItem(
        _ identifier: String, under level: OrderedSet<AXUIElement>, visited: OrderedSet<AXUIElement>, depth: Int, through worker: ProcessRequests
    ) throws(AccessibilityError) -> AXUIElement {
        let read = try worker.visit(level.elements) { node throws(AccessibilityError) in
            let attributes = try node.attributes([.identifier, .children]).answered()
            return (node, try attributes.value(.identifier)?.text, attributes)
        }
        switch read.first(where: { $0.1 == identifier }) {
        case let match?: return match.0
        case nil where depth > 0 && !read.isEmpty:
            let following = try read.map { entry throws(AccessibilityError) in try entry.2.elements(.children) }
            let children = OrderedSet(following.joined()).subtracting(visited)
            return try menuItem(identifier, under: children, visited: visited.union(children), depth: depth - 1, through: worker)
        case nil: throw .absent
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributeValue<AXElementHandle> {
    func requiredFlag() throws(AccessibilityError) -> Bool {
        switch flag {
        case let enabled?: enabled
        case nil: throw .malformed
        }
    }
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
                try await verification.confirm(clock: clock) { remaining async throws(WindowServerError) in
                    switch remaining?() {
                    case let time? where time <= .zero: return false
                    case let timeout: return try await access.closeButton(of: target, timeout: timeout)?.isEnabled == true
                    }
                }
                try await send(action)
            } catch { throw error.afterSubmission }
        default: try await send(action)
        }
    }
}

extension WindowAccess {
    fileprivate func closeButton(of target: WindowRecord, timeout: Duration? = nil) async throws(WindowServerError) -> (isEnabled: Bool?, isFullScreen: Bool)? {
        try await perform(pid: target.ownerPID, priority: .medium, timeout: timeout) { [self] () throws(WindowServerError) in
            switch (try workers?(target.ownerPID), processes) {
            case (let worker?, let processes?):
                try WindowServerError.catching {
                    let state: (isEnabled: Bool?, isFullScreen: Bool)?? = try processes.windows(through: worker).read(target.id) { window throws(AccessibilityError) in
                        let read = try window.attributes([.fullScreen, .closeButton]).answered()
                        return try read.element(.closeButton).map { button throws(AccessibilityError) in
                            (isEnabled: try button.value(.enabled)?.requiredFlag(), isFullScreen: try read.value(.fullScreen)?.requiredFlag() == true)
                        }
                    }
                    return state.flatMap(\.self)
                }
            case (nil, _), (_, nil): nil
            }
        }
    }
}
