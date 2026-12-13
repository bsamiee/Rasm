public import AppKit
internal import Concurrency
public import Desktop
internal import Encoding
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

    public var isExpanded: Bool { isHovered || activePinCount > 0 }

    public init(geometry: NotchGeometry = NotchGeometry(), isHovered: Bool = false, activePinCount: Int = 0, transitionGeneration: UInt64 = 0) {
        self.geometry = geometry
        self.isHovered = isHovered
        self.activePinCount = activePinCount
        self.transitionGeneration = transitionGeneration
    }
}

@Animatable public struct NotchIslandShape: Shape, Sendable {
    public var topCornerRadius: CGFloat
    public var bottomCornerRadius: CGFloat
    @AnimatableIgnored var viewport: CGRect?

    public init(topCornerRadius: CGFloat = SurfaceConfiguration.Notch.hardware.concaveTopCornerRadius, bottomCornerRadius: CGFloat = SurfaceConfiguration.Notch.hardware.bottomCornerRadius) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }

    public func path(in bounds: CGRect) -> Path {
        let rect = viewport ?? bounds
        let bottomRadius = min(max(0, bottomCornerRadius), rect.height * 0.5, rect.width * 0.5)
        return switch topCornerRadius {
        case _ where !rect.isFiniteNonEmpty: Path()
        case ..<0: concaveNotchPath(in: rect, flareRadius: min(-topCornerRadius, rect.width * 0.25, rect.height * 0.5), bottomRadius: bottomRadius)
        default: convexIslandPath(in: rect, topRadius: min(topCornerRadius, rect.width * 0.5, rect.height * 0.5), bottomRadius: bottomRadius)
        }
    }

    private func concaveNotchPath(in rect: CGRect, flareRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        let wallLeft = rect.minX + flareRadius
        let wallRight = rect.maxX - flareRadius
        let floorRadius = min(bottomRadius, (wallRight - wallLeft) * 0.5)

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: wallLeft, y: rect.minY + flareRadius), control: CGPoint(x: wallLeft, y: rect.minY))
        path.addLine(to: CGPoint(x: wallLeft, y: rect.maxY - floorRadius))
        path.addQuadCurve(to: CGPoint(x: wallLeft + floorRadius, y: rect.maxY), control: CGPoint(x: wallLeft, y: rect.maxY))
        path.addLine(to: CGPoint(x: wallRight - floorRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: wallRight, y: rect.maxY - floorRadius), control: CGPoint(x: wallRight, y: rect.maxY))
        path.addLine(to: CGPoint(x: wallRight, y: rect.minY + flareRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: wallRight, y: rect.minY))
        path.closeSubpath()
        return path
    }

    private func convexIslandPath(in rect: CGRect, topRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + topRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + topRadius), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + topRadius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

struct NotchCompanionLayerLayout: Layout {
    let geometry: NotchGeometry
    let notchOffset: CGFloat
    let spacing: CGFloat
    let direction: LayoutDirection

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let wings = subviews.lazy.filter { $0[NotchSlotKey.self] != .body }
        let bodies = subviews.lazy.filter { $0[NotchSlotKey.self] == .body }
        let width =
            proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? {
                let wing =
                    wings.map { wing in
                        let side = (wing[NotchSlotKey.self] == .leading) == (direction == .leftToRight)
                        let available = side ? geometry.leftWingWidth : geometry.rightWingWidth
                        return min(available, wing.sizeThatFits(.unspecified).width + spacing)
                    }.max() ?? 0
                let span = geometry.notchWidth + 2 * wing
                let body = bodies.map { body in body.sizeThatFits(.unspecified).width }.max() ?? 0
                return max(span, body)
            }()
        let bodyHeight = bodies.map { body in body.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? (geometry.menuBarHeight + (bodyHeight > 0 ? spacing + bodyHeight : 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let center = bounds.midX + notchOffset
        let leftEdge = center - geometry.notchWidth * 0.5
        let rightEdge = center + geometry.notchWidth * 0.5
        let height = geometry.menuBarHeight
        subviews.forEach { subview in
            let slot = subview[NotchSlotKey.self]
            switch (slot, (slot == .leading) == (direction == .leftToRight)) {
            case (.leading, true), (.trailing, true):
                let width = max(0, min(leftEdge - bounds.minX, geometry.leftWingWidth) - spacing)
                subview.place(at: CGPoint(x: leftEdge - spacing - width * 0.5, y: bounds.minY + height * 0.5), anchor: .center, proposal: ProposedViewSize(width: width, height: height))
            case (.leading, false), (.trailing, false):
                let width = max(0, min(bounds.maxX - rightEdge, geometry.rightWingWidth) - spacing)
                subview.place(at: CGPoint(x: rightEdge + spacing + width * 0.5, y: bounds.minY + height * 0.5), anchor: .center, proposal: ProposedViewSize(width: width, height: height))
            case (.body, _):
                subview.place(
                    at: CGPoint(x: bounds.midX, y: bounds.minY + height + spacing), anchor: .top, proposal: ProposedViewSize(width: bounds.width, height: max(0, bounds.height - height - spacing)))
            }
        }
    }
}

private struct NotchSlotKey: LayoutValueKey { static let defaultValue: NotchCompanionSlot = .body }

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class NotchSurfacePin {
    private var releaseAction: (@MainActor () -> Void)?

    fileprivate init(releaseAction: @escaping @MainActor () -> Void) { self.releaseAction = releaseAction }

    isolated deinit { invalidate() }

    public func invalidate() { releaseAction.take()?() }
}

@MainActor @Observable public final class NotchBehavior {
    public enum PointerSource: Sendable {
        case appKit
        case owner
    }

    public static let defaultHoverHorizontalSlop: CGFloat = 12

    public private(set) var state: NotchBehaviorState
    public private(set) var activePins: Set<UUID> = []
    package private(set) var lastDisplayMonitorDiagnostic: SystemMonitorDiagnostic?

    public var isExpanded: Bool { state.isExpanded }

    public var transitionGeneration: UInt64 { state.transitionGeneration }

    public var onGeometryChanged: (@MainActor (NotchGeometry) -> Void)?
    public var onExpansionChanged: (@MainActor (Bool, UInt64) -> Void)?

    private let clearanceProvider: @MainActor @Sendable (NSScreen) -> MenuBarClearance?
    package let initialSize: CGSize?
    package private(set) var requestedSize: CGSize?
    private var attachment: (source: NotchGeometry, size: CGSize, bleed: CGFloat, fallback: NSScreen?)?
    private var hoverEnabled = false
    package var presentationStateChanged: (@MainActor (NotchBehaviorState, NotchBehaviorState) -> Void)?
    private var displayTask: Task<Void, Never>?
    private var screenParamToken: NotificationCenter.ObservationToken?
    private var localMouseMoveMonitor: EventMonitor?
    private var globalMouseMoveMonitor: EventMonitor?

    public init(expandedSize: CGSize = NotchGeometry.defaultExpandedSize, clearanceProvider: @escaping @MainActor @Sendable (NSScreen) -> MenuBarClearance? = NotchBehavior.defaultMenuBarClearance) {
        self.initialSize = expandedSize.isPositiveFinite && expandedSize != NotchGeometry.defaultExpandedSize ? expandedSize : nil
        self.clearanceProvider = clearanceProvider
        self.state = NotchBehaviorState(geometry: NotchGeometry(expandedSize: expandedSize))
    }

    isolated deinit {
        onExpansionChanged = nil
        presentationStateChanged = nil
        stopMonitoring()
    }

    public static func defaultMenuBarClearance(on screen: NSScreen) -> MenuBarClearance? {
        screen.workArea().map { area in
            MenuBarClearance(
                displayID: area.id, menuBarHeight: max(area.safeAreaInsets.top, area.frame.maxY - screen.visibleFrame.maxY, NotchGeometry.defaultMenuBarHeight), leftOccupiedMaxX: area.bounds.minX,
                rightOccupiedMinX: area.bounds.maxX, notch: area.notchRect.map { $0.minX..<$0.maxX })
        }
    }

    public static func containsInclusiveMaxY(_ point: CGPoint, in rect: CGRect) -> Bool { point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY }

    public static func hoverHitRect(for geometry: NotchGeometry, isExpanded: Bool, horizontalSlop: CGFloat = defaultHoverHorizontalSlop, bleed: CGFloat = 0) -> CGRect {
        let base = isExpanded ? geometry.expandedFrame(bleed: bleed) : geometry.collapsedFrame()
        return base.insetBy(dx: -horizontalSlop, dy: 0).intersection(geometry.screenFrame)
    }

    public func bind(to screen: NSScreen) {
        let geometry = NotchGeometry.resolve(for: screen, expandedSize: state.geometry.expandedSize, clearance: clearanceProvider(screen))
        place(geometry, size: geometry.expandedSize, bleed: 0, fallback: screen, hover: hoverEnabled)
    }

    public func updateExpandedSize(_ size: CGSize) {
        switch (attachment, size.isPositiveFinite) {
        case (let current?, true):
            requestedSize = size
            place(current.source, size: size, bleed: current.bleed, fallback: current.fallback, hover: hoverEnabled)
        case (nil, true):
            requestedSize = size
            updateState(geometry: state.geometry.sized(size))
        default: break
        }
    }

    package func place(_ source: NotchGeometry, size: CGSize, bleed: CGFloat, fallback: NSScreen?, hover: Bool) {
        attachment = (source, size, bleed, fallback)
        hoverEnabled = hover
        refreshDisplayGeometry()
    }

    public func startMonitoring(pointer: PointerSource = .appKit) {
        screenParamToken =
            screenParamToken
            ?? NotificationCenter.default.addObserver(of: NSApplication.shared, for: NSApplication.DidChangeScreenParametersMessage.self) { [weak self] _ in self?.refreshDisplayGeometry() }
        displayTask =
            displayTask
            ?? {
                switch Result(catching: Desktop.Display.changes) {
                case .success(let stream):
                    lastDisplayMonitorDiagnostic = nil
                    return Task { @MainActor [weak self] in await stream.forEach { _ in self?.refreshDisplayGeometry() } }
                case .failure(let error):
                    lastDisplayMonitorDiagnostic = SystemMonitorDiagnostic(domain: (error as NSError).domain, reason: error.reason.wireCase.label, message: error.localizedDescription)
                    return nil
                }
            }()
        switch pointer {
        case .appKit:
            hoverEnabled = true
            localMouseMoveMonitor =
                localMouseMoveMonitor
                ?? EventMonitor.local(matching: .mouseMoved) { [weak self] event in
                    self?.evaluatePointerLocation(NSEvent.mouseLocation)
                    return event
                }
            globalMouseMoveMonitor = globalMouseMoveMonitor ?? EventMonitor.global(matching: .mouseMoved) { [weak self] _ in self?.evaluatePointerLocation(NSEvent.mouseLocation) }
            evaluatePointerLocation(NSEvent.mouseLocation)
        case .owner:
            localMouseMoveMonitor.take()?.cancel()
            globalMouseMoveMonitor.take()?.cancel()
        }
    }

    public func stopMonitoring() {
        displayTask?.cancel()
        displayTask = nil
        switch screenParamToken.take() {
        case let token?: NotificationCenter.default.removeObserver(token)
        case nil: break
        }
        localMouseMoveMonitor.take()?.cancel()
        globalMouseMoveMonitor.take()?.cancel()
        hoverEnabled = false
        setHovered(false)
    }

    public func setHovered(_ hovered: Bool) { updateState(hovered: hovered) }

    public func evaluatePointerLocation(_ screenPoint: CGPoint, retainingWithin region: CGRect? = nil) {
        let target = Self.hoverHitRect(for: state.geometry, isExpanded: state.isExpanded, bleed: attachment?.bleed ?? 0)
        let hitRect = region.map { target.union($0) } ?? target
        setHovered(hitRect.isFiniteNonEmpty && Self.containsInclusiveMaxY(screenPoint, in: hitRect))
    }

    public func acquirePin() -> NotchSurfacePin {
        let pinID = UUID()
        activePins.insert(pinID)
        updateState(pinCount: activePins.count)
        return NotchSurfacePin { [weak self] in
            switch self {
            case let behavior?:
                behavior.activePins.remove(pinID)
                behavior.updateState(pinCount: behavior.activePins.count)
            case nil: break
            }
        }
    }

    private func refreshDisplayGeometry() {
        let screens = NSScreen.screens
        let source = attachment?.source ?? state.geometry
        let size = attachment?.size ?? state.geometry.expandedSize
        let screen = PanelPlacementResolver.matchedScreen(uuid: source.displayUUID, displayID: source.displayID, in: screens, fallback: attachment?.fallback)
        let geometry =
            screen.map { screen in
                let supplied = source.clearance.flatMap { $0.displayID == screen.cgDirectDisplayID && source.screenFrame == screen.frame ? $0 : nil }
                return NotchGeometry.resolve(for: screen, expandedSize: size, clearance: supplied ?? clearanceProvider(screen))
            } ?? source.sized(size)
        let hitRect = Self.hoverHitRect(for: geometry, isExpanded: isExpanded, bleed: attachment?.bleed ?? 0)
        let hovered = hoverEnabled && hitRect.isFiniteNonEmpty && Self.containsInclusiveMaxY(NSEvent.mouseLocation, in: hitRect)
        updateState(geometry: geometry, hovered: hovered)
    }

    private func updateState(geometry: NotchGeometry? = nil, hovered: Bool? = nil, pinCount: Int? = nil) {
        let previous = state
        let nextHover = hovered ?? previous.isHovered
        let nextPinCount = pinCount ?? previous.activePinCount
        let expansionChanged = (nextHover || nextPinCount > 0) != previous.isExpanded
        let candidate = NotchBehaviorState(
            geometry: geometry ?? previous.geometry, isHovered: nextHover, activePinCount: nextPinCount,
            transitionGeneration: expansionChanged ? previous.transitionGeneration &+ 1 : previous.transitionGeneration)
        let update = candidate == previous ? nil : candidate
        switch update {
        case let next?:
            state = next
            presentationStateChanged?(previous, next)
            let geometryUpdate = state.geometry == next.geometry && previous.geometry != next.geometry ? next.geometry : nil
            switch geometryUpdate {
            case let changed?: onGeometryChanged?(changed)
            case nil: break
            }
            let expansionUpdate = state.transitionGeneration == next.transitionGeneration && expansionChanged ? (next.isExpanded, next.transitionGeneration) : nil
            switch expansionUpdate {
            case (let expanded, let generation)?: onExpansionChanged?(expanded, generation)
            case nil: break
            }
        case nil: break
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct NotchFadeMask: View {
    public init() {}

    public var body: some View {
        LinearGradient(
            stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.72), .init(color: .black.opacity(0.65), location: 0.90), .init(color: .clear, location: 1)], startPoint: .top,
            endPoint: .bottom)
    }
}

public struct NotchExteriorShadowModifier: ViewModifier {
    @Environment(\.theme) private var theme

    private let shape: NotchIslandShape
    private let radius: CGFloat?
    private let isVisible: Bool
    private let color: Color?

    public init(shape: NotchIslandShape, radius: CGFloat? = nil, isVisible: Bool = true, color: Color? = nil) {
        self.shape = shape
        self.radius = radius
        self.isVisible = isVisible
        self.color = color
    }

    public func body(content: Content) -> some View {
        let notch = theme.surface.notch
        let resolvedRadius = isVisible ? (radius ?? notch.exteriorShadowRadius) : 0
        let resolvedColor = color ?? Color.black.opacity(notch.exteriorShadowOpacity)
        return content.background {
            switch resolvedRadius {
            case ...0: EmptyView()
            default:
                shape.fill(resolvedColor).shadow(color: resolvedColor, radius: resolvedRadius, y: notch.exteriorShadowYOffset).overlay { shape.blendMode(.destinationOut) }.compositingGroup()
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    public func notchSlot(_ slot: NotchCompanionSlot) -> some View { layoutValue(key: NotchSlotKey.self, value: slot) }

    public func notchFadeMask() -> some View { mask(NotchFadeMask()) }

    public func notchExteriorShadow(shape: NotchIslandShape, radius: CGFloat? = nil, color: Color? = nil, isVisible: Bool = true) -> some View {
        modifier(NotchExteriorShadowModifier(shape: shape, radius: radius, isVisible: isVisible, color: color))
    }
}
