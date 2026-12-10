import Algorithms
import AppKit
public import Appearance
public import Foundation
import Interaction
public import Motion
import Pointer
public import SwiftUI

// --- [CONSTANTS] -----------------------------------------------------------------------

private let drawerGripDepth: CGFloat = 24
private let drawerDismissDistance: CGFloat = 44
private let drawerDismissVelocity: CGFloat = 320

// --- [TYPES] ---------------------------------------------------------------------------

public enum DrawerExtent: Hashable, Sendable {
    case points(CGFloat)
    case fraction(CGFloat)

    public func resolve(in limit: CGFloat) -> CGFloat? {
        guard limit.isFinite, limit > 0 else { return nil }
        return switch self {
            case .points(let value) where value.isFinite && value > 0: min(value, limit)
            case .fraction(let value) where value.isFinite && value > 0 && value <= 1: value * limit
            default: nil
        }
    }
}

public enum DrawerDragResolution: Equatable, Sendable {
    case snap(detent: DrawerExtent, velocity: Double)
    case dismiss(departureExtent: CGFloat, velocity: Double)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DrawerStops: Equatable, Sendable {
    public struct Stop: Equatable, Sendable {
        public let detent: DrawerExtent
        public let extent: CGFloat
    }

    public let limit: CGFloat
    public let gripDepth: CGFloat
    public let resolvedStops: [Stop]
    public let selected: Stop
    public let minimum: CGFloat
    public let maximum: CGFloat
    public let canResize: Bool

    private let detents: [DrawerExtent]
    private let allowsDismissal: Bool
    private let resolutionInset: CGFloat

    public init(
        _ detents: [DrawerExtent],
        selection: DrawerExtent,
        limit: CGFloat,
        allowsDismissal: Bool,
    ) {
        let safeLimit = limit.isFinite && limit > 0 ? limit : 0
        self.detents = detents
        self.allowsDismissal = allowsDismissal
        self.limit = safeLimit

        let preferredDepth = min(drawerGripDepth, safeLimit * 0.5)
        let preferred = Self.bounds(of: detents, in: safeLimit - preferredDepth)
        let preferredResizes = preferred.map { bounds in bounds.min.extent + preferredDepth < bounds.max.extent + preferredDepth } ?? false
        let full = preferredResizes ? nil : Self.bounds(of: detents, in: safeLimit)
        let inlineGrip = full.flatMap { bounds in
            bounds.min.extent < bounds.max.extent ? min(preferredDepth, bounds.min.extent * 0.5) : nil
        }
        let inset = preferredResizes || (allowsDismissal && inlineGrip == nil) ? preferredDepth : 0
        resolutionInset = inset
        gripDepth = inlineGrip ?? inset

        let available = max(0, safeLimit - inset)
        let stops = Self.resolvedStops(detents, in: available).map { stop in
            Stop(detent: stop.detent, extent: stop.extent + inset)
        }
        resolvedStops = stops

        let extrema = stops.minAndMax { lhs, rhs in lhs.extent < rhs.extent }
        let minStop = extrema?.min.extent ?? (available + inset)
        let maxStop = extrema?.max.extent ?? (available + inset)
        minimum = minStop
        maximum = maxStop
        canResize = minStop < maxStop

        selected =
            if let matching = stops.first(where: { stop in stop.detent == selection }) {
                matching
            } else if let resolved = selection.resolve(in: available), detents.contains(selection) {
                Stop(detent: selection, extent: resolved + inset)
            } else {
                extrema?.min ?? Stop(detent: .fraction(1), extent: minStop)
            }
    }

    public func resolved(in limit: CGFloat) -> Self {
        limit == self.limit ? self : Self(detents, selection: selected.detent, limit: limit, allowsDismissal: allowsDismissal)
    }

    public func visibleExtent(
        outwardOffset: CGFloat,
        canDismiss: Bool,
        rubberBand: RubberBand = .standard,
    ) -> CGFloat {
        guard outwardOffset.isFinite else { return selected.extent }
        let raw = selected.extent - outwardOffset
        if raw > maximum {
            let excess = Double(raw - maximum)
            return maximum + CGFloat(rubberBand.offset(for: excess, dimension: Double(max(1, limit))))
        }
        if !canDismiss, raw < minimum {
            let undershoot = Double(minimum - raw)
            return max(0, minimum - CGFloat(rubberBand.offset(for: undershoot, dimension: Double(max(1, limit)))))
        }
        return max(0, raw)
    }

    public func dimmingProgress(for extent: CGFloat) -> Double {
        guard maximum > 0, extent.isFinite else { return 0 }
        return min(max(Double(extent / maximum), 0), 1)
    }

    public func nearest(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> DrawerExtent? {
        let candidate = resolvedStops
            .filter { stop in includes(stop.extent) }
            .min { lhs, rhs in
                (abs(lhs.extent - target), lhs.extent) < (abs(rhs.extent - target), rhs.extent)
            }
        guard let candidate else { return nil }
        let currentIncluded = includes(selected.extent)
        return currentIncluded && abs(selected.extent - target) <= abs(candidate.extent - target)
            ? selected.detent
            : candidate.detent
    }

    public func resolveDragEnd(
        outwardOffset: CGFloat,
        outwardVelocity: CGFloat,
        canDismiss: Bool,
        canResize: Bool,
    ) -> DrawerDragResolution {
        let currentExtent = visibleExtent(outwardOffset: outwardOffset, canDismiss: canDismiss)
        let momentum = QuarticMomentum(initialVelocity: Double(outwardVelocity), deceleration: QuarticMomentum.defaultDeceleration)
        let projectedExtent = currentExtent - CGFloat(momentum.totalOffset)
        let dismissThreshold = minimum - min(drawerDismissDistance, minimum * 0.5)

        if canDismiss,
            (currentExtent < minimum && min(currentExtent, projectedExtent) <= dismissThreshold)
                || (outwardVelocity >= drawerDismissVelocity && currentExtent <= minimum + drawerDismissDistance)
        {
            let relative = MotionScale.relativeVelocity(
                gestureVelocity: Double(-outwardVelocity),
                from: Double(currentExtent),
                to: 0,
            )
            return .dismiss(departureExtent: currentExtent, velocity: relative)
        }

        if canResize,
            let targetDetent = nearest(to: projectedExtent),
            let targetStop = resolvedStops.first(where: { stop in stop.detent == targetDetent })
        {
            let relative = MotionScale.relativeVelocity(
                gestureVelocity: Double(-outwardVelocity),
                from: Double(currentExtent),
                to: Double(targetStop.extent),
            )
            return .snap(detent: targetDetent, velocity: relative)
        }

        return .snap(detent: selected.detent, velocity: 0)
    }

    private static func resolvedStops(_ detents: [DrawerExtent], in limit: CGFloat) -> [Stop] {
        detents.compactMap { detent in
            detent.resolve(in: limit).map { extent in Stop(detent: detent, extent: extent) }
        }
    }

    private static func bounds(of detents: [DrawerExtent], in limit: CGFloat) -> (min: Stop, max: Stop)? {
        resolvedStops(detents, in: limit).minAndMax { lhs, rhs in lhs.extent < rhs.extent }
    }
}

public struct DrawerScrollHandoff: Equatable, Sendable {
    public private(set) var isAtScrollBoundary: Bool

    public init(isAtScrollBoundary: Bool = true) {
        self.isAtScrollBoundary = isAtScrollBoundary
    }

    public mutating func updateScrollGeometry(_ geometry: ScrollGeometry, edge: Edge) {
        let offset =
            switch edge {
                case .bottom, .top: geometry.contentOffset.y + geometry.contentInsets.top
                case .leading, .trailing: geometry.contentOffset.x + geometry.contentInsets.leading
            }
        isAtScrollBoundary = offset <= 0.5
    }

    public func shouldAdmitDrawerDrag(outwardDelta: CGFloat) -> Bool {
        isAtScrollBoundary && outwardDelta > 0
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Drawer<Content: View>: View {
    @Environment(OverlayController.self) private var controller: OverlayController?
    @Environment(\.overlayContext) private var overlayContext
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    @State private var viewport: CGFloat?
    @State private var dragOutwardOffset: CGFloat?
    @State private var departureExtent: CGFloat?
    @State private var snapVelocity: Double = 0
    @State private var scrollHandoff = DrawerScrollHandoff()
    @State private var isEvaluatingVeto = false

    @Binding private var selection: DrawerExtent
    private let edge: Edge
    private let detents: [DrawerExtent]
    private let crossExtent: DrawerExtent
    private let gripLabel: Text
    private let allowsScrollHandoff: Bool
    private let closeVeto: OverlayCloseVeto?
    private let onDimmingChange: (@MainActor (Double) -> Void)?
    private let content: Content

    public init(
        detents: [DrawerExtent],
        selection: Binding<DrawerExtent>,
        gripLabel: Text,
        edge: Edge = .bottom,
        crossExtent: DrawerExtent = .fraction(1),
        allowsScrollHandoff: Bool = true,
        closeVeto: OverlayCloseVeto? = nil,
        onDimmingChange: (@MainActor (Double) -> Void)? = nil,
        @ContentBuilder content: () -> Content,
    ) {
        self.edge = edge
        self.detents = detents
        _selection = selection
        self.gripLabel = gripLabel
        self.crossExtent = crossExtent
        self.allowsScrollHandoff = allowsScrollHandoff
        self.closeVeto = closeVeto
        self.onDimmingChange = onDimmingChange
        self.content = content()
    }

    public var body: some View {
        let gripEdge = resolvedGripEdge(for: edge)
        let isVertical = edge == .top || edge == .bottom
        let allowsDismissal = overlayContext?.allowsInteractiveDismissal ?? true
        let stops = DrawerStops(detents, selection: selection, limit: viewport ?? 0, allowsDismissal: allowsDismissal)
        let windowActive = controller?.isWindowActive ?? true
        let entryLive = overlayContext?.phase.isLive ?? true
        let canInteract = isEnabled && windowActive && entryLive && !isEvaluatingVeto
        let canResize = canInteract && stops.canResize
        let canDismiss = canInteract && allowsDismissal && stops.limit > 0
        let activeOutward = dragOutwardOffset ?? 0
        let extent = departureExtent ?? stops.visibleExtent(outwardOffset: activeOutward, canDismiss: canDismiss)
        let showsGrip = stops.canResize || allowsDismissal
        let dimming = stops.dimmingProgress(for: extent)

        let dragAxis: Drag.AxisLock = isVertical ? .vertical : .horizontal
        let springAnimation = MotionScale.standard.spring(for: .snappy).map { spring in
            Animation.ballisticSpring(spring, initialVelocityScale: snapVelocity)
        }
        let resolvedAnimation = motionPolicy.resolve(springAnimation)

        DrawerLayout(
            vertical: isVertical,
            gripEdge: gripEdge,
            crossExtent: crossExtent,
            stops: stops,
            extent: extent,
        ) {
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    isVertical ? proxy.size.height : proxy.size.width
                } action: { length in
                    viewport = length
                }

            bodyContainer(
                isVertical: isVertical,
                stops: stops,
                canResize: canResize,
                canDismiss: canDismiss,
                dragAxis: dragAxis,
            )
            .accessibilityHidden(extent <= stops.gripDepth)

            if showsGrip {
                gripperView(
                    vertical: isVertical,
                    gripEdge: gripEdge,
                    stops: stops,
                    canResize: canResize,
                    canDismiss: canDismiss,
                    dragAxis: dragAxis,
                )
                .accessibilityHidden(extent == 0 || !(canResize || canDismiss))
            }
        }
        .surface(.panel, in: ConcentricRectangle())
        .onChange(of: dimming, initial: true) { _, value in
            onDimmingChange?(value)
        }
        .animation(dragOutwardOffset == nil ? resolvedAnimation : nil, value: extent)
        .animation(resolvedAnimation, value: selection)
    }

    @ViewBuilder
    private func bodyContainer(
        isVertical: Bool,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
        dragAxis: Drag.AxisLock,
    ) -> some View {
        let sign = outwardSign(for: resolvedGripEdge(for: edge))
        VStack(spacing: 0) {
            content
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .contentShape(.interaction, .rect)
        .onScrollGeometryChange(for: ScrollGeometry.self) { geometry in
            geometry
        } action: { _, geometry in
            scrollHandoff.updateScrollGeometry(geometry, edge: edge)
        }
        .pointerDrag(
            Drag.Configuration(minimumDistance: 6, axisLock: dragAxis, isCancellableByScrollGesture: false, cancelsOnEscape: true),
            isEnabled: allowsScrollHandoff && (canResize || canDismiss),
            shouldBegin: { _ in scrollHandoff.isAtScrollBoundary },
        ) { transition in
            handleDragTransition(transition, vertical: isVertical, sign: sign, stops: stops, canResize: canResize, canDismiss: canDismiss)
        }
    }

    private func gripperView(
        vertical: Bool,
        gripEdge: CGRectEdge,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
        dragAxis: Drag.AxisLock,
    ) -> some View {
        let sign = outwardSign(for: gripEdge)
        let interactive = canResize || canDismiss

        return Color.clear
            .overlay {
                Capsule()
                    .fill(theme.colors.secondary)
                    .frame(maxWidth: vertical ? 28 : 4, maxHeight: vertical ? 4 : 28)
                    .allowsHitTesting(false)
            }
            .contentShape(.interaction, .rect)
            .pointerStyle(canResize ? (vertical ? .rowResize : .columnResize) : nil)
            .pointerDrag(
                Drag.Configuration(minimumDistance: 2, axisLock: dragAxis, isCancellableByScrollGesture: true, cancelsOnEscape: true),
                isEnabled: interactive,
            ) { transition in
                handleDragTransition(transition, vertical: vertical, sign: sign, stops: stops, canResize: canResize, canDismiss: canDismiss)
            }
            .layoutDirectionBehavior(.fixed)
            .allowsHitTesting(interactive)
            .accessibilityRepresentation {
                let dismissButton = Button {
                    requestDismiss(departureExtent: nil)
                } label: {
                    Text("Dismiss", bundle: .module)
                }
                if canResize {
                    gripLabel
                        .accessibilityValue(
                            Text(
                                Double(stops.limit > 0 ? stops.selected.extent / stops.limit : 0),
                                format: .percent.precision(.fractionLength(0)),
                            )
                        )
                        .accessibilityAdjustableAction { adjustment in
                            let next = stops.nearest(to: stops.selected.extent) { extent in
                                switch adjustment {
                                    case .increment: extent > stops.selected.extent
                                    case .decrement: extent < stops.selected.extent
                                    @unknown default: false
                                }
                            }
                            if let next { selection = next }
                        }
                        .accessibilityActions {
                            if canDismiss { dismissButton }
                        }
                } else if canDismiss {
                    dismissButton
                }
            }
    }

    private func handleDragTransition(
        _ transition: Drag.Transition,
        vertical: Bool,
        sign: CGFloat,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
    ) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                let travel = vertical ? sample.translation.height : sample.translation.width
                let outward = travel * sign
                if allowsScrollHandoff, !scrollHandoff.shouldAdmitDrawerDrag(outwardDelta: outward), dragOutwardOffset == nil {
                    return
                }
                dragOutwardOffset = outward
            case (.ended, let sample?):
                let travel = vertical ? sample.translation.height : sample.translation.width
                let velocity = vertical ? sample.velocity.dy : sample.velocity.dx
                let resolution = stops.resolveDragEnd(
                    outwardOffset: travel * sign,
                    outwardVelocity: velocity * sign,
                    canDismiss: canDismiss,
                    canResize: canResize,
                )
                dragOutwardOffset = nil
                switch resolution {
                    case .snap(let detent, let relativeVelocity):
                        snapVelocity = relativeVelocity
                        selection = detent
                    case .dismiss(let departure, let relativeVelocity):
                        snapVelocity = relativeVelocity
                        requestDismiss(departureExtent: departure)
                }
            case (.cancelled, _):
                dragOutwardOffset = nil
                snapVelocity = 0
            case (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                break
        }
    }

    private func requestDismiss(departureExtent proposedDeparture: CGFloat?) {
        guard !isEvaluatingVeto else { return }
        if let closeVeto {
            isEvaluatingVeto = true
            Task { @MainActor in
                let decision = await closeVeto(.gesture)
                isEvaluatingVeto = false
                guard decision == .allow else {
                    departureExtent = nil
                    return
                }
                if let proposedDeparture {
                    departureExtent = proposedDeparture
                }
                overlayContext?.dismiss()
            }
        } else {
            if let proposedDeparture {
                departureExtent = proposedDeparture
            }
            overlayContext?.dismiss()
        }
    }

    private func resolvedGripEdge(for edge: Edge) -> CGRectEdge {
        switch (edge, direction) {
            case (.top, _): .maxYEdge
            case (.bottom, _): .minYEdge
            case (.leading, .leftToRight), (.trailing, .rightToLeft): .maxXEdge
            case (.trailing, .leftToRight), (.leading, .rightToLeft): .minXEdge
            @unknown default: .minYEdge
        }
    }

    private func outwardSign(for gripEdge: CGRectEdge) -> CGFloat {
        switch gripEdge {
            case .minYEdge, .minXEdge: 1
            case .maxYEdge, .maxXEdge: -1
        }
    }
}

private struct DrawerLayout: Layout {
    let vertical: Bool
    let gripEdge: CGRectEdge
    let crossExtent: DrawerExtent
    let stops: DrawerStops
    var extent: CGFloat

    var animatableData: CGFloat {
        get { extent }
        set { extent = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let offered = availableSize(proposal, content: subviews.dropFirst().first)
        let limit = vertical ? offered.height : offered.width
        let cross = vertical ? offered.width : offered.height
        let breadth = crossExtent.resolve(in: cross) ?? cross
        let visible = stops.limit == limit ? min(limit, max(0, extent)) : stops.resolved(in: limit).selected.extent
        return vertical ? CGSize(width: breadth, height: visible) : CGSize(width: visible, height: breadth)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let content = subviews.dropFirst().first
        let grip = subviews.dropFirst(2).first
        let offered = availableSize(ProposedViewSize(bounds.size), content: content)
        let limit = vertical ? offered.height : offered.width
        let depth = grip == nil ? 0 : min(stops.resolved(in: limit).gripDepth, vertical ? bounds.height : bounds.width)
        let (gripFrame, contentFrame) = bounds.divided(atDistance: depth, from: gripEdge)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(offered))
        content?.place(at: contentFrame.origin, anchor: .topLeading, proposal: ProposedViewSize(contentFrame.size))
        grip?.place(at: gripFrame.origin, anchor: .topLeading, proposal: ProposedViewSize(gripFrame.size))
    }

    private func availableSize(_ proposal: ProposedViewSize, content: LayoutSubview?) -> CGSize {
        let width = proposal.width.flatMap { value in value.isFinite ? value : nil }
        let height = proposal.height.flatMap { value in value.isFinite ? value : nil }
        let ideal = width == nil || height == nil ? content?.sizeThatFits(.unspecified) ?? .zero : .zero
        return CGSize(
            width: width ?? (ideal.width.isFinite ? ideal.width : 0),
            height: height ?? (ideal.height.isFinite ? ideal.height : 0),
        )
    }
}
