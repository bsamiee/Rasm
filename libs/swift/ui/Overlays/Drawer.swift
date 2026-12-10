private import Algorithms
private import Appearance
private import CasePaths
public import Foundation
public import Interaction
public import Motion
private import Pointer
public import SwiftUI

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

// --- [CONSTANTS] -----------------------------------------------------------------------

private let drawerGripDepth: CGFloat = 24
private let drawerDismissVelocity: CGFloat = 320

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
            stops.first { stop in stop.detent == selection }
            ?? (detents.contains(selection) ? selection.resolve(in: available).map { Stop(detent: selection, extent: $0 + inset) } : nil)
            ?? extrema?.min
            ?? Stop(detent: .fraction(1), extent: minStop)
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
        let proposed = selected.extent - outwardOffset
        let dimension = Double(max(1, limit))
        return switch (proposed > maximum, !canDismiss && proposed < minimum) {
            case (true, _):
                maximum + CGFloat(rubberBand.offset(for: Double(proposed - maximum), dimension: dimension))
            case (false, true):
                max(0, minimum - CGFloat(rubberBand.offset(for: Double(minimum - proposed), dimension: dimension)))
            case (false, false):
                max(0, proposed)
        }
    }

    public func dimmingProgress(for extent: CGFloat) -> Double {
        guard maximum > 0, extent.isFinite else { return 0 }
        return min(max(Double(extent / maximum), 0), 1)
    }

    public func nearest(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> DrawerExtent? {
        let candidate =
            resolvedStops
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
        let momentum = QuarticMomentum(initialVelocity: Double(outwardVelocity))
        let projectedExtent = currentExtent - CGFloat(momentum.totalOffset)
        let dismissDistance = OverlayGesture.defaultDismissThreshold
        let dismissThreshold = minimum - min(dismissDistance, minimum * 0.5)

        if canDismiss,
            (currentExtent < minimum && min(currentExtent, projectedExtent) <= dismissThreshold)
                || (outwardVelocity >= drawerDismissVelocity && currentExtent <= minimum + dismissDistance)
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
    public enum WheelStep: Equatable, Sendable {
        case update(outwardOffset: CGFloat)
        case finish(outwardOffset: CGFloat)
        case cancel
    }

    private static let boundaryTolerance: CGFloat = 0.5

    public private(set) var isAtScrollBoundary: Bool

    public init(isAtScrollBoundary: Bool = true) {
        self.isAtScrollBoundary = isAtScrollBoundary
    }

    public mutating func updateScrollGeometry(_ geometry: ScrollGeometry, edge: Edge, layoutDirection: LayoutDirection = .leftToRight) {
        let tolerance = Self.boundaryTolerance
        isAtScrollBoundary =
            switch (edge, layoutDirection) {
                case (.bottom, _):
                    geometry.contentOffset.y + geometry.contentInsets.top <= tolerance
                case (.top, _):
                    geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom <= geometry.containerSize.height + tolerance
                        || geometry.visibleRect.maxY >= geometry.contentSize.height + geometry.contentInsets.bottom - tolerance
                case (.trailing, .leftToRight), (.leading, .rightToLeft):
                    geometry.contentOffset.x + geometry.contentInsets.leading <= tolerance
                case (.leading, .leftToRight), (.trailing, .rightToLeft):
                    geometry.contentSize.width + geometry.contentInsets.leading + geometry.contentInsets.trailing <= geometry.containerSize.width + tolerance
                        || geometry.visibleRect.maxX >= geometry.contentSize.width + geometry.contentInsets.trailing - tolerance
                @unknown default:
                    geometry.contentOffset.y + geometry.contentInsets.top <= tolerance
            }
    }

    public func canBeginDrawerDrag(outwardDelta: CGFloat) -> Bool {
        isAtScrollBoundary && outwardDelta > 0
    }

    public func evaluateWheel(
        sample: WheelSample,
        sequence: WheelSequence<CGFloat>,
        outwardOffset: CGFloat,
        sign: CGFloat,
    ) -> (sequence: WheelSequence<CGFloat>, step: WheelStep, consumed: Bool)? {
        let delta = sample.delta * sign
        guard
            let next = sequence.receiving(
                sample,
                position: outwardOffset,
                advance: { current in (sample.startsSequence ? 0 : current) + delta },
                finalize: { current in current },
            )
        else { return nil }
        if sample.phase.contains(.cancelled) {
            return (.idle, .cancel, next.consumed)
        }
        return switch next.sequence {
            case .direct:
                (next.sequence, .update(outwardOffset: next.position), next.consumed)
            case .handoff, .momentum, .idle:
                (.idle, .finish(outwardOffset: next.position), next.consumed)
        }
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
    @State private var departure: (extent: CGFloat, velocity: Double)?
    @State private var scrollHandoff = DrawerScrollHandoff()
    @State private var wheelSequence = WheelSequence<CGFloat>.idle

    @Binding private var selection: DrawerExtent
    private let edge: Edge
    private let detents: [DrawerExtent]
    private let crossExtent: DrawerExtent
    private let gripLabel: Text
    private let allowsScrollHandoff: Bool
    private let onDimmingChange: (@MainActor (Double) -> Void)?
    private let content: Content

    public init(
        detents: [DrawerExtent],
        selection: Binding<DrawerExtent>,
        gripLabel: Text,
        edge: Edge = .bottom,
        crossExtent: DrawerExtent = .fraction(1),
        allowsScrollHandoff: Bool = true,
        onDimmingChange: (@MainActor (Double) -> Void)? = nil,
        @ContentBuilder content: () -> Content,
    ) {
        self.edge = edge
        self.detents = detents
        _selection = selection
        self.gripLabel = gripLabel
        self.crossExtent = crossExtent
        self.allowsScrollHandoff = allowsScrollHandoff
        self.onDimmingChange = onDimmingChange
        self.content = content()
    }

    public var body: some View {
        let axis: (isVertical: Bool, gripEdge: CGRectEdge, sign: CGFloat) =
            switch edge {
                case .top: (true, .maxYEdge, -1)
                case .bottom: (true, .minYEdge, 1)
                case .leading: (false, .maxXEdge, -1)
                case .trailing: (false, .minXEdge, 1)
            }
        let allowsDismissal = overlayContext?.allowsInteractiveDismissal == true
        let stops = DrawerStops(detents, selection: selection, limit: viewport ?? 0, allowsDismissal: allowsDismissal)
        let windowActive = controller?.isWindowActive ?? true
        let entryInteractive =
            switch overlayContext?.phase {
                case nil, .presenting, .presented: true
                case .queued, .awaitingCloseVeto, .dismissing, .finished: false
            }
        let canInteract = isEnabled && windowActive && entryInteractive
        let canResize = canInteract && stops.canResize
        let canDismiss = canInteract && allowsDismissal && stops.limit > 0
        let activeOutward = dragOutwardOffset ?? 0
        let isDeparting = overlayContext?.phase.is(\.dismissing) == true
        let extent =
            departure.map { released in isDeparting ? 0 : released.extent }
            ?? stops.visibleExtent(outwardOffset: activeOutward, canDismiss: canDismiss)
        let showsGrip = stops.canResize || allowsDismissal
        let dimming = stops.dimmingProgress(for: extent)

        let dragAxis: Drag.AxisLock = axis.isVertical ? .vertical : .horizontal
        DrawerLayout(
            vertical: axis.isVertical,
            gripEdge: axis.gripEdge,
            crossExtent: crossExtent,
            stops: stops,
            extent: extent,
        ) {
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    axis.isVertical ? proxy.size.height : proxy.size.width
                } action: { length in
                    viewport = length
                }

            bodyContainer(
                isVertical: axis.isVertical,
                sign: axis.sign,
                stops: stops,
                canResize: canResize,
                canDismiss: canDismiss,
                dragAxis: dragAxis,
            )
            .accessibilityHidden(extent <= stops.gripDepth)

            if showsGrip {
                gripperView(
                    vertical: axis.isVertical,
                    sign: axis.sign,
                    stops: stops,
                    canResize: canResize,
                    canDismiss: canDismiss,
                    dragAxis: dragAxis,
                )
                .accessibilityHidden(extent == 0 || !(canResize || canDismiss))
            }
        }
        .surface(.panel)
        .onChange(of: dimming, initial: true) { _, value in
            onDimmingChange?(value)
        }
        .onChange(of: overlayContext?.phase) { previous, current in
            if case .awaitingCloseVeto = previous, current == .presented || current == .presenting {
                departure = nil
            }
        }
        .onDisappear {
            wheelSequence = .idle
            dragOutwardOffset = nil
            departure = nil
        }
        .trackingMotionVelocity(dragOutwardOffset != nil)
        .transaction(value: extent) { transaction in
            guard !transaction.disablesAnimations else { return }
            let animation: Animation? =
                switch (dragOutwardOffset, isDeparting, departure) {
                    case (.some, _, _): nil
                    case (nil, true, let released?): springAnimation(initialVelocity: released.velocity)
                    case (nil, _, _): transaction.animation ?? springAnimation()
                }
            transaction.animation = motionPolicy.resolve(animation, reducedAnimation: theme.motion.reducedCrossfadeAnimation)
        }
    }

    @ContentBuilder
    private func bodyContainer(
        isVertical: Bool,
        sign: CGFloat,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
        dragAxis: Drag.AxisLock,
    ) -> some View {
        VStack(spacing: 0) {
            content
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .clipped()
        .contentShape(.interaction, .rect)
        .onScrollGeometryChange(for: ScrollGeometry.self, of: \.self) { _, geometry in
            scrollHandoff.updateScrollGeometry(geometry, edge: edge, layoutDirection: direction)
        }
        .pointerDrag(
            Drag.Configuration(minimumDistance: 6, axisLock: dragAxis, isCancellableByScrollGesture: false),
            isEnabled: allowsScrollHandoff && (canResize || canDismiss),
            shouldBegin: { _ in scrollHandoff.isAtScrollBoundary },
        ) { transition in
            handleDragTransition(
                transition,
                vertical: isVertical,
                sign: sign,
                stops: stops,
                canResize: canResize,
                canDismiss: canDismiss,
                requiresScrollHandoff: true,
            )
        }
    }

    private func gripperView(
        vertical: Bool,
        sign: CGFloat,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
        dragAxis: Drag.AxisLock,
    ) -> some View {
        let interactive = canResize || canDismiss
        let wheelAxis: Axis = vertical ? .vertical : .horizontal

        return Color.clear
            .overlay {
                Capsule()
                    .fill(theme.colors.secondary)
                    .frame(maxWidth: vertical ? 28 : 4, maxHeight: vertical ? 4 : 28)
                    .allowsHitTesting(false)
            }
            .contentShape(.interaction, .rect)
            .pointerStyle(canResize ? (vertical ? .rowResize : .columnResize) : nil)
            .onWheelScroll { event in
                guard interactive,
                    let sample = WheelSample(event, axis: wheelAxis),
                    let result = scrollHandoff.evaluateWheel(
                        sample: sample,
                        sequence: wheelSequence,
                        outwardOffset: dragOutwardOffset ?? 0,
                        sign: sign,
                    )
                else { return false }
                wheelSequence = result.sequence
                switch result.step {
                    case .update(let outward):
                        dragOutwardOffset = outward
                    case .finish(let outward):
                        finishGesture(outwardOffset: outward, outwardVelocity: 0, stops: stops, canResize: canResize, canDismiss: canDismiss)
                    case .cancel:
                        dragOutwardOffset = nil
                }
                return result.consumed
            }
            .pointerDrag(
                Drag.Configuration(axisLock: dragAxis),
                isEnabled: interactive,
            ) { transition in
                handleDragTransition(
                    transition,
                    vertical: vertical,
                    sign: sign,
                    stops: stops,
                    canResize: canResize,
                    canDismiss: canDismiss,
                    requiresScrollHandoff: false,
                )
            }
            .layoutDirectionBehavior(.fixed)
            .allowsHitTesting(interactive)
            .accessibilityRepresentation {
                let dismissButton = Button {
                    overlayContext?.dismiss(reason: .gesture)
                } label: {
                    Text("Dismiss", bundle: .module)
                }
                switch (canResize, canDismiss) {
                    case (true, _):
                        gripLabel
                            .accessibilityValue(
                                Text(
                                    Double(stops.limit > 0 ? stops.selected.extent / stops.limit : 0),
                                    format: .percent.precision(.fractionLength(0)),
                                )
                            )
                            .accessibilityAdjustableAction { adjustment in
                                let matches: (CGFloat) -> Bool =
                                    switch adjustment {
                                        case .increment: { extent in extent > stops.selected.extent }
                                        case .decrement: { extent in extent < stops.selected.extent }
                                        @unknown default: { _ in false }
                                    }
                                if let next = stops.nearest(to: stops.selected.extent, where: matches) {
                                    selection = next
                                }
                            }
                            .accessibilityActions {
                                if canDismiss { dismissButton }
                            }
                    case (false, true):
                        dismissButton
                    case (false, false):
                        EmptyView()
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
        requiresScrollHandoff: Bool,
    ) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                let travel = vertical ? sample.translation.height : sample.translation.width
                let outward = travel * sign
                if requiresScrollHandoff, allowsScrollHandoff, dragOutwardOffset == nil, !scrollHandoff.canBeginDrawerDrag(outwardDelta: outward) {
                    return
                }
                dragOutwardOffset = outward
            case (.ended, let sample?):
                if requiresScrollHandoff, allowsScrollHandoff, dragOutwardOffset == nil {
                    return
                }
                let travel = vertical ? sample.translation.height : sample.translation.width
                let velocity = vertical ? sample.velocity.dy : sample.velocity.dx
                finishGesture(
                    outwardOffset: travel * sign,
                    outwardVelocity: velocity * sign,
                    stops: stops,
                    canResize: canResize,
                    canDismiss: canDismiss,
                )
            case (.cancelled, _):
                dragOutwardOffset = nil
            case (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                break
        }
    }

    private func finishGesture(
        outwardOffset: CGFloat,
        outwardVelocity: CGFloat,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
    ) {
        let resolution = stops.resolveDragEnd(
            outwardOffset: outwardOffset,
            outwardVelocity: outwardVelocity,
            canDismiss: canDismiss,
            canResize: canResize,
        )
        switch resolution {
            case .snap(let detent, let velocity):
                let animation = motionPolicy.resolve(springAnimation(initialVelocity: velocity), reducedAnimation: theme.motion.reducedCrossfadeAnimation)
                withAnimation(animation) {
                    dragOutwardOffset = nil
                    selection = detent
                }
            case .dismiss(let extent, let velocity):
                departure = (extent, velocity)
                dragOutwardOffset = nil
                overlayContext?.dismiss(reason: .gesture)
        }
    }

    private func springAnimation(initialVelocity: Double = 0) -> Animation? {
        theme.motion.spring(for: .snappy).map { spring in
            Animation.ballisticSpring(spring, initialVelocity: initialVelocity)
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
