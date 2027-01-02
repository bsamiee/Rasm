internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import MacOSSPI
internal import OrderedCollections
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public enum SystemWindowAction: CaseIterable, Hashable, Sendable {
    @TaggedCodable(tag: "layout") public enum Tiling: CaseIterable, Hashable, Sendable {
        case fill, center, returnToPreviousSize
        case half(edge: Direction)
        case quarter(corner: GridCell.Corner)
        case halves(first: Direction)
        case halfAndQuarters(first: Direction)
        case quarters

        public static let allCases: [Self] = {
            let corners = GridCell.Corner.allCases.map(Self.quarter)
            let edges = Direction.allCases.flatMap { edge -> [Self] in [.half(edge: edge), .halves(first: edge), .halfAndQuarters(first: edge)] }
            return [.fill, .center, .returnToPreviousSize, .quarters] + corners + edges
        }()

        fileprivate var selector: Selector {
            switch self {
            case .fill: #selector(NSWindow._zoomFill(_:))
            case .center: #selector(NSWindow._zoomCenter(_:))
            case .returnToPreviousSize: #selector(NSWindow._zoomUntile(_:))
            case .half(.left): #selector(NSWindow._zoomLeft(_:))
            case .half(.right): #selector(NSWindow._zoomRight(_:))
            case .half(.up): #selector(NSWindow._zoomTop(_:))
            case .half(.down): #selector(NSWindow._zoomBottom(_:))
            case .quarter(.topLeft): #selector(NSWindow._zoomTopLeft(_:))
            case .quarter(.topRight): #selector(NSWindow._zoomTopRight(_:))
            case .quarter(.bottomLeft): #selector(NSWindow._zoomBottomLeft(_:))
            case .quarter(.bottomRight): #selector(NSWindow._zoomBottomRight(_:))
            case .halves(.left): #selector(NSWindow._zoomLeftAndRight(_:))
            case .halves(.right): #selector(NSWindow._zoomRightAndLeft(_:))
            case .halves(.up): #selector(NSWindow._zoomTopAndBottom(_:))
            case .halves(.down): #selector(NSWindow._zoomBottomAndTop(_:))
            case .quarters: #selector(NSWindow._zoomQuarters(_:))
            case .halfAndQuarters(.left): #selector(NSWindow._zoomLeftThreeUp(_:))
            case .halfAndQuarters(.right): #selector(NSWindow._zoomRightThreeUp(_:))
            case .halfAndQuarters(.up): #selector(NSWindow._zoomTopThreeUp(_:))
            case .halfAndQuarters(.down): #selector(NSWindow._zoomBottomThreeUp(_:))
            }
        }
    }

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
    case tile(Tiling)

    public static let allCases: [Self] = [.enterFullScreen, .exitFullScreen, .toggleFullScreen, .minimize, .unminimize, .minimizeAll, .close, .zoom] + Tiling.allCases.map(Self.tile)

    private var route: (direct: Direct?, selector: Selector) {
        switch self {
        case .enterFullScreen, .exitFullScreen: (.attribute(.fullScreen, self == .enterFullScreen), #selector(NSWindow.toggleFullScreen(_:)))
        case .toggleFullScreen: (.toggle(.fullScreen), #selector(NSWindow.toggleFullScreen(_:)))
        case .minimize: (.attribute(.minimized, true), #selector(NSWindow.performMiniaturize(_:)))
        case .unminimize: (.attribute(.minimized, false), #selector(NSWindow.deminiaturize(_:)))
        case .close: (.button(.closeButton), #selector(NSWindow.performClose(_:)))
        case .zoom: (.button(.zoomButton), #selector(NSWindow.performZoom(_:)))
        case .minimizeAll: (nil, #selector(NSApplication.miniaturizeAll(_:)))
        case .tile(let layout): (nil, layout.selector)
        }
    }

    func perform(on element: AXUIElement, windowID: CGWindowID?, through worker: ProcessRequests, menuDepth: Int) throws(AccessibilityError) {
        let route = route
        let direct = Result { () throws(AccessibilityError) -> Void? in try route.direct?.perform(on: element, through: worker) }
        switch (direct, route.direct) {
        case (.success(.some), _): return
        case (.failure(let error), _) where !error.isAbsent || error == .missing: throw error
        case (.failure, .attribute(.fullScreen, let requested)) where try element.value(.fullScreen).required(or: .absent).flag.required() == requested: return
        case (.success(nil), _), (.failure, _):
            let application = windowID.map { _ in worker.application } ?? element
            let bar = try application.element(.menuBar).required(or: .absent)
            let item = try menuItem(NSStringFromSelector(route.selector), under: [bar], visited: [bar], depth: menuDepth, through: worker)
            let focused = try windowID.flatMap { _ throws(AccessibilityError) in try application.element(.focusedWindow)?.associatedWindow(for: worker.pid) }
            try AccessibilityError.require((self == .minimizeAll) == (windowID == nil) && focused == windowID, .absent)
            try item.requireReceiver(worker.pid)
            try item.perform(.press)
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

extension ServerConnection {
    public func minimizeAll(of process: ProcessInstance, menuSearchDepth: Int? = nil) async throws(WindowServerError) {
        try requireOpen()
        try process.requireLiving()
        let access = try windowAccess.incumbent(for: process.pid)
        try await access.perform(pid: process.pid, priority: .medium, call: .action) { () throws(WindowServerError) in
            try process.requireLiving()
            try access.send(.system(.minimizeAll, menuSearchDepth: menuSearchDepth), kCGNullWindowID, process.pid)
        }
    }

    public func perform(
        _ action: SystemWindowAction, on window: WindowRecord, menuSearchDepth: Int? = nil, verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let target = try currentWindow(matching: window)
        let access = try windowAccess.incumbent(for: target.ownerPID)
        func send(_ action: SystemWindowAction) async throws(WindowServerError) {
            try await access.perform(pid: target.ownerPID, priority: .medium, call: .action) { () throws(WindowServerError) in
                _ = try self.currentWindow(matching: target)
                try access.send(.system(action, menuSearchDepth: menuSearchDepth), target.id, target.ownerPID)
            }
        }
        switch action {
        case .close where try await access.closeButton(of: target).map({ $0.isEnabled == false && $0.isFullScreen }) == true:
            try await send(.exitFullScreen)
            do throws(WindowServerError) {
                try await verification.confirm(clock: clock) { timeout async throws(WindowServerError) in try await access.closeButton(of: target, timeout: timeout)?.isEnabled == true }
                try await send(action)
            } catch { throw error.afterSubmission }
        case .close, .enterFullScreen, .exitFullScreen, .toggleFullScreen, .minimize, .unminimize, .minimizeAll, .zoom, .tile: try await send(action)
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

extension AXUIElement { fileprivate func requireReceiver(_ pid: pid_t) throws(AccessibilityError) { try AccessibilityError.require((actualProcess ?? process) == pid, .incomplete(.unavailable)) } }
