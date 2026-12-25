public import AppKit
internal import Concurrency
public import Desktop
internal import Pointer
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum NotchCompanionSlot: Hashable, Sendable {
    case leading
    case trailing
    case body
}

private struct NotchSlotKey: LayoutValueKey { static let defaultValue: NotchCompanionSlot = .body }

enum NotchArrangement: Equatable, Sendable {
    case split
    case gathered(NotchCompanionSlot)

    init(leading: CGFloat, trailing: CGFloat, before: CGFloat, after: CGFloat) {
        self =
            switch (leading <= before && trailing <= after, leading + trailing <= after, leading + trailing <= before) {
            case (true, _, _), (false, false, false): .split
            case (false, true, _): .gathered(.trailing)
            case (false, false, true): .gathered(.leading)
            }
    }
}

struct NotchCompanionLayerLayout: Layout {
    let geometry: NotchGeometry
    let notchOffset: CGFloat
    let flare: CGFloat
    let spacing: CGFloat

    private func freeWidths(in direction: LayoutDirection) -> (before: CGFloat, after: CGFloat) {
        direction == .rightToLeft ? (geometry.rightWingWidth, geometry.leftWingWidth) : (geometry.leftWingWidth, geometry.rightWingWidth)
    }

    private func widths(of subviews: Subviews) -> (leading: CGFloat, trailing: CGFloat) {
        func width(of slot: NotchCompanionSlot) -> CGFloat { subviews.lazy.filter { $0[NotchSlotKey.self] == slot }.map { $0.sizeThatFits(.unspecified).width + spacing }.max() ?? 0 }
        return (width(of: .leading), width(of: .trailing))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let bodies = subviews.lazy.filter { $0[NotchSlotKey.self] == .body }
        let width =
            proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? {
                let (parts, free) = (widths(of: subviews), freeWidths(in: subviews.layoutDirection))
                let wing: CGFloat =
                    switch NotchArrangement(leading: parts.leading, trailing: parts.trailing, before: free.before, after: free.after) {
                    case .split: max(min(parts.leading, free.before), min(parts.trailing, free.after))
                    case .gathered: parts.leading + parts.trailing
                    }
                let body = bodies.map { body in body.sizeThatFits(.unspecified).width }.max() ?? 0
                return max(geometry.notchWidth + 2 * wing, body) + 2 * flare
            }()
        let bodyHeight = bodies.map { body in body.sizeThatFits(ProposedViewSize(width: max(0, width - 2 * flare), height: nil)).height }.max() ?? 0
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? (geometry.menuBarHeight + (bodyHeight > 0 ? spacing + bodyHeight : 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let room = bounds.insetBy(dx: min(flare, bounds.width * 0.5), dy: 0)
        let center = bounds.midX + (subviews.layoutDirection == .rightToLeft ? -notchOffset : notchOffset)
        let (start, end) = (center - geometry.notchWidth * 0.5, center + geometry.notchWidth * 0.5)
        let (parts, free) = (widths(of: subviews), freeWidths(in: subviews.layoutDirection))
        let (before, after) = (max(0, min(start - room.minX, free.before)), max(0, min(room.maxX - end, free.after)))
        let places: (leading: (x: CGFloat, width: CGFloat), trailing: (x: CGFloat, width: CGFloat)) =
            switch NotchArrangement(leading: parts.leading, trailing: parts.trailing, before: before.rounded(.up), after: after.rounded(.up)) {
            case .split: ((start - before, before - spacing), (end + spacing, after - spacing))
            case .gathered(.leading): ((start - parts.trailing - parts.leading, parts.leading - spacing), (start - parts.trailing, parts.trailing - spacing))
            case .gathered: ((end + spacing, parts.leading - spacing), (end + parts.leading + spacing, parts.trailing - spacing))
            }
        let bar = geometry.menuBarHeight
        func place(_ subview: LayoutSubview, at place: (x: CGFloat, width: CGFloat)) {
            let width = max(0, place.width)
            subview.place(at: CGPoint(x: place.x + width * 0.5, y: bounds.minY + bar * 0.5), anchor: .center, proposal: ProposedViewSize(width: width, height: bar))
        }
        subviews.forEach { subview in
            switch subview[NotchSlotKey.self] {
            case .leading: place(subview, at: places.leading)
            case .trailing: place(subview, at: places.trailing)
            case .body:
                subview.place(at: CGPoint(x: bounds.midX, y: bounds.minY + bar + spacing), anchor: .top, proposal: ProposedViewSize(width: room.width, height: max(0, bounds.height - bar - spacing)))
            }
        }
    }
}

@Animatable public struct NotchIslandShape: Shape, Sendable {
    public var topCornerRadius: CGFloat
    public var bottomCornerRadius: CGFloat
    @AnimatableIgnored var viewport: CGRect?

    public init(topCornerRadius: CGFloat = SurfaceStyle.Notch().concaveTopCornerRadius, bottomCornerRadius: CGFloat = SurfaceStyle.Notch().bottomCornerRadius) {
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
        let resolvedRadius = isVisible ? (radius ?? notch.exteriorShadow.radius) : 0
        let resolvedColor = color ?? Color.black.opacity(notch.exteriorShadow.opacity)
        return content.background {
            switch resolvedRadius {
            case ...0: EmptyView()
            default:
                shape.fill(resolvedColor).shadow(color: resolvedColor, radius: resolvedRadius, y: notch.exteriorShadow.yOffset).overlay { shape.blendMode(.destinationOut) }.compositingGroup()
                    .allowsHitTesting(false)
            }
        }
    }
}

@MainActor public final class NotchSurfacePin {
    private var releaseAction: (@MainActor () -> Void)?

    fileprivate init(releaseAction: @escaping @MainActor () -> Void) { self.releaseAction = releaseAction }

    isolated deinit { invalidate() }

    public func invalidate() { releaseAction.take()?() }
}

@MainActor @Observable public final class NotchBehavior {
    public private(set) var geometry: NotchGeometry
    private(set) var lastDisplayError: DesktopError?
    private var hover = NotchHover()
    public var hidesStrip = false

    @ObservationIgnored public var hoverSlop: CGFloat
    @ObservationIgnored public var pressDelay: Duration
    @ObservationIgnored public var swipeDistance: CGFloat?
    @ObservationIgnored package let initialSize: CGSize?
    @ObservationIgnored package private(set) var requestedSize: CGSize?
    @ObservationIgnored package var onChange: (@MainActor (_ isSameGeometry: Bool) -> Void)?
    @ObservationIgnored private let clearanceProvider: @MainActor @Sendable (NSScreen) -> MenuBarClearance?
    @ObservationIgnored private var attachment: (source: NotchGeometry, size: CGSize, bleed: CGFloat, fallback: NSScreen?)?
    @ObservationIgnored private var dwell: HoverDwell?
    @ObservationIgnored private var swipe = NotchSwipe()
    @ObservationIgnored private var wait: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var screenParamToken: NotificationCenter.ObservationToken?
    @ObservationIgnored private var pointerMonitors: [EventMonitor] = []

    public init(
        expandedSize: CGSize = NotchGeometry.defaultExpandedSize, hoverSlop: CGFloat = 12, pressDelay: Duration = .milliseconds(400), swipeDistance: CGFloat? = 30,
        clock: any Clock<Duration> = ContinuousClock(), clearanceProvider: @escaping @MainActor @Sendable (NSScreen) -> MenuBarClearance? = NotchBehavior.defaultMenuBarClearance
    ) {
        initialSize = expandedSize.isPositiveFinite && expandedSize != NotchGeometry.defaultExpandedSize ? expandedSize : nil
        self.hoverSlop = hoverSlop
        self.pressDelay = pressDelay
        self.swipeDistance = swipeDistance
        self.clock = clock
        self.clearanceProvider = clearanceProvider
        geometry = NotchGeometry(expandedSize: expandedSize)
    }

    isolated deinit {
        displayTask?.cancel()
        wait?.cancel()
    }

    public var isExpanded: Bool { hover.isOpen }

    public static func defaultMenuBarClearance(on screen: NSScreen) -> MenuBarClearance? {
        screen.display().map { display in
            MenuBarClearance(
                displayID: display.id, menuBarHeight: max(display.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY, NotchGeometry.defaultMenuBarHeight),
                leftOccupiedMaxX: display.bounds.minX, rightOccupiedMinX: display.bounds.maxX, notch: display.notch.map { $0.minX..<$0.maxX })
        }
    }

    // --- [PLACEMENT]

    public func bind(to screen: NSScreen) {
        place(NotchGeometry.resolve(for: screen, expandedSize: geometry.expandedSize, clearance: clearanceProvider(screen)), size: geometry.expandedSize, bleed: 0, fallback: screen, dwell: dwell)
    }

    public func updateExpandedSize(_ size: CGSize) {
        switch (attachment, size.isPositiveFinite) {
        case (let current?, true):
            requestedSize = size
            place(current.source, size: size, bleed: current.bleed, fallback: current.fallback, dwell: dwell)
        case (nil, true):
            requestedSize = size
            update(geometry: geometry.sized(size))
        default: break
        }
    }

    func place(_ source: NotchGeometry, size: CGSize, bleed: CGFloat, fallback: NSScreen?, dwell: HoverDwell?, offscreen: Bool = false) {
        attachment = offscreen ? nil : (source, size, bleed, fallback)
        self.dwell = dwell
        switch attachment {
        case .some: refreshDisplayGeometry()
        case nil: update(geometry: source.sized(size))
        }
    }

    private func refreshDisplayGeometry() {
        let source = attachment?.source ?? geometry
        let size = attachment?.size ?? geometry.expandedSize
        let screens = NSScreen.screens
        let fallback = attachment?.fallback ?? screens.first { $0.safeAreaInsets.top > 0 }
        let screen = PanelPlacementResolver.matchedScreen(uuid: source.displayUUID, displayID: source.displayID, in: screens, fallback: fallback)
        let resolved = screen.map { screen -> NotchGeometry in
            let supplied = source.clearance.flatMap { $0.displayID.rawValue == screen.cgDirectDisplayID && source.screenFrame == screen.frame ? $0 : nil }
            var geometry = NotchGeometry.resolve(for: screen, expandedSize: size, clearance: supplied ?? clearanceProvider(screen))
            geometry.floatingGap = source.floatingGap
            return geometry
        }
        update(geometry: resolved ?? source.sized(size), .regionChanged(under: NSEvent.mouseLocation))
    }

    private func update(geometry next: NotchGeometry? = nil, _ event: NotchHover.Event? = nil, within moving: CGRect? = nil) {
        let previous = (geometry: geometry, isExpanded: isExpanded, target: hover.pendingTarget)
        geometry = next ?? geometry
        event.map { hover.receive($0, in: region(within: moving), dwell: dwell, at: ProcessInfo.processInfo.systemUptime) }
        switch hover.pendingTarget {
        case previous.target: break
        case let target: wait = target.map(dwelling)
        }
        switch (geometry == previous.geometry, isExpanded == previous.isExpanded) {
        case (true, true): break
        case (let isSameGeometry, _): onChange?(isSameGeometry)
        }
    }

    // --- [POINTER]

    private func region(within moving: CGRect? = nil) -> CGRect {
        let frame = isExpanded ? geometry.expandedFrame(bleed: attachment?.bleed ?? 0) : geometry.collapsedFrame()
        let reach = frame.insetBy(dx: -hoverSlop, dy: 0).intersection(geometry.screenFrame)
        return moving.map(reach.union) ?? reach
    }

    private func dwelling(to target: Bool) -> Task<Void, Never> {
        let delay = dwell.map { target ? $0.enterDelay : $0.exitDelay } ?? .zero
        return Task { [weak self, clock] in
            switch await Result(catching: { () async throws(any Error) in try await clock.sleep(for: delay) }) {
            case .success where !Task.isCancelled: self?.update(.dwelled(target: target))
            case .success, .failure: break
            }
        }
    }

    public func startMonitoring(pointer: PointerEventSource = .appKit) {
        screenParamToken =
            screenParamToken
            ?? NotificationCenter.default.addObserver(of: NSApplication.shared, for: NSApplication.DidChangeScreenParametersMessage.self) { [weak self] _ in self?.refreshDisplayGeometry() }
        displayTask =
            displayTask
            ?? {
                switch Result(catching: Desktop.Display.reconfigurations) {
                case .success(let stream):
                    lastDisplayError = nil
                    return Task { @MainActor [weak self] in await stream.forEach { _ in self?.refreshDisplayGeometry() } }
                case .failure(let error):
                    lastDisplayError = error
                    return nil
                }
            }()
        switch pointer {
        case .appKit where pointerMonitors.isEmpty:
            dwell = dwell ?? .asymmetric
            pointerMonitors = [
                .global(matching: .mouseMoved) { [weak self] _ in self?.follow(NSEvent.mouseLocation) },
                .local(matching: .mouseMoved) { [weak self] event in
                    self?.follow(NSEvent.mouseLocation)
                    return event
                }
            ]
            follow(NSEvent.mouseLocation)
        case .appKit: follow(NSEvent.mouseLocation)
        case .owner: pointerMonitors = []
        }
    }

    public func stopMonitoring() {
        displayTask.take()?.cancel()
        screenParamToken = nil
        pointerMonitors = []
        update(.stopped)
        dwell = nil
    }

    public func follow(_ point: CGPoint, within moving: CGRect? = nil, isOverOwnWindow: () -> Bool = { false }) {
        update(.moved(to: point, isOverOwnWindow: isExpanded && !region(within: moving).includes(point) && isOverOwnWindow()), within: moving)
    }

    func acceptsPress(_ event: NSEvent) -> Bool { hover.acceptsPress(at: event.timestamp, after: pressDelay) }

    func scroll(_ event: WheelEvent, at point: CGPoint) {
        let frame = isExpanded ? geometry.expandedFrame(bleed: attachment?.bleed ?? 0) : geometry.collapsedFrame()
        let bar = frame.divided(atDistance: max(geometry.notchHeight, geometry.menuBarHeight), from: .maxYEdge).slice.insetBy(dx: -hoverSlop, dy: 0)
        let step = swipe.next(on: event, isInside: bar.includes(point), distance: swipeDistance ?? .infinity)
        swipe = step.state
        switch step.opens {
        case true?: open()
        case false?: close()
        case nil: break
        }
    }

    // --- [CONTROL]

    func click() { update(.clicked) }

    public func open() { update(.opened) }

    public func close() { update(.closed) }

    public func acquirePin() -> NotchSurfacePin {
        let id = UUID()
        update(.held(id))
        return NotchSurfacePin { [weak self] in self?.update(.released(id)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NotchIslandShape {
    public var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed }

    var flare: CGFloat { max(0, -topCornerRadius) }
}

extension View {
    public func notchSlot(_ slot: NotchCompanionSlot) -> some View { layoutValue(key: NotchSlotKey.self, value: slot) }

    public func notchFadeMask() -> some View { mask { NotchFadeMask() } }

    public func notchExteriorShadow(shape: NotchIslandShape, radius: CGFloat? = nil, color: Color? = nil, isVisible: Bool = true) -> some View {
        modifier(NotchExteriorShadowModifier(shape: shape, radius: radius, isVisible: isVisible, color: color))
    }
}
