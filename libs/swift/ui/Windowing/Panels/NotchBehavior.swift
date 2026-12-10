public import AppKit
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public typealias MenuBarClearanceProvider = @MainActor @Sendable (NSScreen) -> MenuBarClearance?

public enum NotchCompanionSlot: Hashable, Sendable {
    case leading
    case trailing
    case body
}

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

public struct NotchIslandShape: Shape, Sendable {
    public var topCornerRadius: CGFloat
    public var bottomCornerRadius: CGFloat

    public var animatableData: AnimatableValues<CGFloat, CGFloat> {
        get { AnimatableValues(topCornerRadius, bottomCornerRadius) }
        set { (topCornerRadius, bottomCornerRadius) = newValue.value }
    }

    public init(topCornerRadius: CGFloat = -12, bottomCornerRadius: CGFloat = 18) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }

    public func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let bottomRadius = min(max(0, bottomCornerRadius), rect.height * 0.5, rect.width * 0.5)
        return switch topCornerRadius {
            case ..<0:
                concaveNotchPath(in: rect, flareRadius: min(-topCornerRadius, rect.width * 0.25, rect.height * 0.5), bottomRadius: bottomRadius)
            default:
                convexIslandPath(in: rect, topRadius: min(topCornerRadius, rect.width * 0.5, rect.height * 0.5), bottomRadius: bottomRadius)
        }
    }

    private func concaveNotchPath(in rect: CGRect, flareRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        let wallLeft = rect.minX + flareRadius
        let wallRight = rect.maxX - flareRadius

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: wallLeft, y: rect.minY + flareRadius),
            control: CGPoint(x: wallLeft, y: rect.minY),
        )
        path.addLine(to: CGPoint(x: wallLeft, y: rect.maxY - bottomRadius))
        path.addQuadCurve(
            to: CGPoint(x: wallLeft + bottomRadius, y: rect.maxY),
            control: CGPoint(x: wallLeft, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: wallRight - bottomRadius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: wallRight, y: rect.maxY - bottomRadius),
            control: CGPoint(x: wallRight, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: wallRight, y: rect.minY + flareRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: wallRight, y: rect.minY),
        )
        path.closeSubpath()
        return path
    }

    private func convexIslandPath(in rect: CGRect, topRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + topRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + topRadius),
            control: CGPoint(x: rect.maxX, y: rect.minY),
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius),
            control: CGPoint(x: rect.minX, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + topRadius, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY),
        )
        path.closeSubpath()
        return path
    }
}

public struct NotchCompanionLayerLayout: Layout, Sendable {
    public let notchWidth: CGFloat
    public let barHeight: CGFloat
    public let spacing: CGFloat

    public init(notchWidth: CGFloat, barHeight: CGFloat, spacing: CGFloat = 8) {
        self.notchWidth = max(0, notchWidth)
        self.barHeight = max(0, barHeight)
        self.spacing = max(0, spacing)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width =
            proposal.width
            ?? max(
                notchWidth,
                subviews.map { view in view.sizeThatFits(.unspecified).width }.max() ?? 0,
            )
        let bodyHeight =
            subviews
            .filter { view in view[NotchSlotKey.self] == .body }
            .map { view in view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
            .max() ?? 0
        return CGSize(width: width, height: barHeight + (bodyHeight > 0 ? spacing + bodyHeight : 0))
    }

    public func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let wingWidth = max(0, (bounds.width - notchWidth) * 0.5 - spacing)
        for subview in subviews {
            switch subview[NotchSlotKey.self] {
                case .leading:
                    subview.place(
                        at: CGPoint(x: bounds.minX + wingWidth * 0.5, y: bounds.minY + barHeight * 0.5),
                        anchor: .center,
                        proposal: ProposedViewSize(width: wingWidth, height: barHeight),
                    )
                case .trailing:
                    subview.place(
                        at: CGPoint(x: bounds.maxX - wingWidth * 0.5, y: bounds.minY + barHeight * 0.5),
                        anchor: .center,
                        proposal: ProposedViewSize(width: wingWidth, height: barHeight),
                    )
                case .body:
                    subview.place(
                        at: CGPoint(x: bounds.midX, y: bounds.minY + barHeight + spacing),
                        anchor: .top,
                        proposal: ProposedViewSize(width: bounds.width, height: max(0, bounds.height - barHeight - spacing)),
                    )
            }
        }
    }
}

private struct NotchSlotKey: LayoutValueKey {
    static let defaultValue: NotchCompanionSlot = .body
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
    public private(set) var lastDisplayMonitorDiagnostic: SystemMonitorDiagnostic?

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
            do throws(DesktopError) {
                let stream = try Desktop.Display.changes()
                lastDisplayMonitorDiagnostic = nil
                displayTask = Task { @MainActor [weak self] in
                    for await _ in stream {
                        guard !Task.isCancelled else { return }
                        self?.refreshDisplayGeometry()
                    }
                }
            } catch {
                lastDisplayMonitorDiagnostic = SystemMonitorDiagnostic(
                    domain: (error as NSError).domain,
                    reason: error.reason.wireCase.label,
                    message: error.localizedDescription,
                )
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

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct NotchFadeMask: View {
    public init() {}

    public var body: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.72),
                .init(color: .black.opacity(0.65), location: 0.90),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom,
        )
    }
}

public struct NotchExteriorShadowModifier: ViewModifier {
    private let shape: NotchIslandShape
    private let radius: CGFloat
    private let color: Color

    public init(shape: NotchIslandShape, radius: CGFloat, isVisible: Bool, color: Color = .black.opacity(0.45)) {
        self.shape = shape
        self.radius = isVisible ? radius : 0
        self.color = color
    }

    public func body(content: Content) -> some View {
        content.background {
            if radius > 0 {
                shape
                    .fill(color)
                    .shadow(color: color, radius: radius, y: 4)
                    .overlay {
                        shape.blendMode(.destinationOut)
                    }
                    .compositingGroup()
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    public func notchSlot(_ slot: NotchCompanionSlot) -> some View {
        layoutValue(key: NotchSlotKey.self, value: slot)
    }

    public func notchFadeMask() -> some View {
        mask(NotchFadeMask())
    }

    public func notchExteriorShadow(
        shape: NotchIslandShape,
        radius: CGFloat = 14,
        color: Color = .black.opacity(0.45),
        isVisible: Bool = true,
    ) -> some View {
        modifier(NotchExteriorShadowModifier(shape: shape, radius: radius, isVisible: isVisible, color: color))
    }
}
