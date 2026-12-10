public import AppKit
internal import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

public typealias MenuBarClearanceProvider = @MainActor @Sendable (NSScreen) -> MenuBarClearance?

// --- [MODELS] --------------------------------------------------------------------------

public struct NotchBehaviorState: Equatable, Sendable {
    public var geometry: NotchGeometry
    public var isHovered: Bool
    public var activePinCount: Int
    public var transitionGeneration: UInt64

    public var isExpanded: Bool {
        isHovered || activePinCount > 0
    }

    public init(
        geometry: NotchGeometry = NotchGeometry(),
        isHovered: Bool = false,
        activePinCount: Int = 0,
        transitionGeneration: UInt64 = 0,
    ) {
        self.geometry = geometry
        self.isHovered = isHovered
        self.activePinCount = activePinCount
        self.transitionGeneration = transitionGeneration
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class NotchSurfacePin {
    private var releaseAction: (@MainActor () -> Void)?

    fileprivate init(releaseAction: @escaping @MainActor () -> Void) {
        self.releaseAction = releaseAction
    }

    isolated deinit {
        invalidate()
    }

    public func invalidate() {
        guard let action = releaseAction else { return }
        releaseAction = nil
        action()
    }
}

@MainActor
@Observable
public final class NotchBehavior {
    public static let defaultHoverHorizontalSlop: CGFloat = 12

    public private(set) var state: NotchBehaviorState
    public private(set) var activePins: Set<UUID> = []
    public private(set) var lastDisplayMonitorError: String?

    public var isExpanded: Bool {
        state.isExpanded
    }

    public var transitionGeneration: UInt64 {
        state.transitionGeneration
    }

    public var onGeometryChanged: (@MainActor (NotchGeometry) -> Void)?
    public var onExpansionChanged: (@MainActor (Bool, UInt64) -> Void)?

    private let clearanceProvider: MenuBarClearanceProvider
    private var expandedSize: CGSize
    private var displayTask: Task<Void, Never>?
    private var screenParamToken: NotificationCenter.ObservationToken?
    private var localMouseMoveMonitor: Any?
    private var globalMouseMoveMonitor: Any?

    public init(
        expandedSize: CGSize = NotchGeometry.defaultExpandedSize,
        clearanceProvider: @escaping MenuBarClearanceProvider = NotchBehavior.defaultMenuBarClearance,
    ) {
        self.expandedSize = expandedSize
        self.clearanceProvider = clearanceProvider
        self.state = NotchBehaviorState(geometry: NotchGeometry(expandedSize: expandedSize))
    }

    isolated deinit {
        stopMonitoring()
    }

    public static func defaultMenuBarClearance(on screen: NSScreen) -> MenuBarClearance? {
        let left = screen.auxiliaryTopLeftArea ?? .zero
        let right = screen.auxiliaryTopRightArea ?? .zero
        let height = max(screen.safeAreaInsets.top, max(0, screen.frame.maxY - screen.visibleFrame.maxY))
        return MenuBarClearance(leftEdgeWidth: left.width, rightEdgeWidth: right.width, barHeight: height)
    }

    public static func containsInclusiveMaxY(_ point: CGPoint, in rect: CGRect) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
    }

    public static func hoverHitRect(
        for geometry: NotchGeometry,
        isExpanded: Bool,
        horizontalSlop: CGFloat = defaultHoverHorizontalSlop,
    ) -> CGRect {
        let base = isExpanded ? geometry.expandedFrame() : geometry.collapsedFrame()
        return base.insetBy(dx: -horizontalSlop, dy: 0)
    }

    public func bind(to screen: NSScreen) {
        let clearance = clearanceProvider(screen)
        let resolved = NotchGeometry.resolve(for: screen, expandedSize: expandedSize, clearance: clearance)
        guard resolved != state.geometry else { return }
        state.geometry = resolved
        onGeometryChanged?(resolved)
    }

    public func updateExpandedSize(_ size: CGSize) {
        expandedSize = size
        if let screen = resolvedTargetScreen() {
            bind(to: screen)
        }
    }

    public func startMonitoring() {
        if screenParamToken == nil {
            screenParamToken = NotificationCenter.default.addObserver(
                of: NSApplication.shared,
                for: NSApplication.DidChangeScreenParametersMessage.self,
            ) { [weak self] _ in
                self?.refreshDisplayGeometry()
            }
        }
        if displayTask == nil {
            switch Result(catching: { () throws(DesktopError) in try Desktop.Display.changes() }) {
                case .success(let stream):
                    lastDisplayMonitorError = nil
                    displayTask = Task { @MainActor [weak self] in
                        for await _ in stream {
                            guard !Task.isCancelled else { return }
                            self?.refreshDisplayGeometry()
                        }
                    }
                case .failure(let error):
                    lastDisplayMonitorError = String(describing: error)
            }
        }
        if localMouseMoveMonitor == nil {
            localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.evaluatePointerLocation(NSEvent.mouseLocation)
                return event
            }
        }
        if globalMouseMoveMonitor == nil {
            globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.evaluatePointerLocation(NSEvent.mouseLocation)
                }
            }
        }
    }

    public func stopMonitoring() {
        displayTask?.cancel()
        displayTask = nil
        screenParamToken.take().map(NotificationCenter.default.removeObserver)
        localMouseMoveMonitor.take().map(NSEvent.removeMonitor)
        globalMouseMoveMonitor.take().map(NSEvent.removeMonitor)
    }

    public func setHovered(_ hovered: Bool) {
        updateState { next in
            next.isHovered = hovered
        }
    }

    public func evaluatePointerLocation(_ screenPoint: CGPoint) {
        let hitRect = Self.hoverHitRect(for: state.geometry, isExpanded: state.isExpanded)
        setHovered(Self.containsInclusiveMaxY(screenPoint, in: hitRect))
    }

    public func acquirePin() -> NotchSurfacePin {
        let pinID = UUID()
        activePins.insert(pinID)
        updateState { next in
            next.activePinCount = activePins.count
        }
        return NotchSurfacePin { [weak self] in
            guard let self else { return }
            activePins.remove(pinID)
            updateState { next in
                next.activePinCount = activePins.count
            }
        }
    }

    private func refreshDisplayGeometry() {
        guard let screen = resolvedTargetScreen() else { return }
        bind(to: screen)
    }

    private func resolvedTargetScreen() -> NSScreen? {
        let screens = NSScreen.screens
        return PanelPlacementResolver.matchedScreen(
            uuid: state.geometry.displayUUID,
            displayID: nil,
            in: screens,
            fallback: screens.first,
        )
    }

    private func updateState(_ mutate: (inout NotchBehaviorState) -> Void) {
        let previousExpanded = state.isExpanded
        mutate(&state)
        let nextExpanded = state.isExpanded
        guard nextExpanded != previousExpanded else { return }
        state.transitionGeneration &+= 1
        onExpansionChanged?(nextExpanded, state.transitionGeneration)
    }
}
