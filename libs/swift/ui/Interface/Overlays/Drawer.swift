internal import Algorithms
internal import AppKit
private import CasePathsCore
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum DrawerExtent: Hashable, Sendable {
    case points(CGFloat)
    case fraction(CGFloat)

    public func resolve(in limit: CGFloat) -> CGFloat? {
        switch (self, limit.isFinite && limit > 0) {
        case (.points(let value), true) where value.isFinite && value > 0: min(value, limit)
        case (.fraction(let value), true) where value.isFinite && value > 0 && value <= 1: value * limit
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
    private let selection: DrawerExtent
    private let preferredGripDepth: CGFloat
    private let allowsDismissal: Bool

    public init(_ detents: [DrawerExtent], selection: DrawerExtent, limit: CGFloat, allowsDismissal: Bool, gripDepth: CGFloat = PanelMetrics.standard.drawerGripDepth) {
        let safeLimit = limit.isFinite && limit > 0 ? limit : 0
        self.detents = detents
        self.selection = selection
        self.preferredGripDepth = gripDepth.isFinite && gripDepth >= 0 ? gripDepth : PanelMetrics.standard.drawerGripDepth
        self.allowsDismissal = allowsDismissal
        self.limit = safeLimit

        let preferredDepth = min(preferredGripDepth, safeLimit * 0.5)
        let insetStops = Self.resolvedStops(detents, in: safeLimit - preferredDepth)
        let extrema = insetStops.minAndMax { lhs, rhs in lhs.extent < rhs.extent }
        let grip: (depth: CGFloat, stops: [Stop]) =
            switch extrema {
            case let bounds? where bounds.min.extent < bounds.max.extent: (preferredDepth, insetStops.map { stop in Stop(detent: stop.detent, extent: stop.extent + preferredDepth) })
            default: Self.inlineStops(detents, limit: safeLimit, preferredDepth: preferredDepth, allowsDismissal: allowsDismissal, insetStops: insetStops)
            }
        self.gripDepth = grip.depth
        let stops = grip.stops
        resolvedStops = stops

        let bounds = stops.minAndMax { lhs, rhs in lhs.extent < rhs.extent }
        let minStop = bounds?.min.extent ?? safeLimit
        let maxStop = bounds?.max.extent ?? safeLimit
        minimum = minStop
        maximum = maxStop
        canResize = minStop < maxStop

        selected = stops.first { stop in stop.detent == selection } ?? bounds?.min ?? Stop(detent: .fraction(1), extent: minStop)
    }

    public func resolved(in limit: CGFloat) -> Self { limit == self.limit ? self : Self(detents, selection: selection, limit: limit, allowsDismissal: allowsDismissal, gripDepth: preferredGripDepth) }

    public func visibleExtent(outwardOffset: CGFloat, canDismiss: Bool, rubberBand: RubberBand = .standard) -> CGFloat {
        let proposed = selected.extent - (outwardOffset.isFinite ? outwardOffset : 0)
        let dimension = Double(max(1, limit))
        return switch (proposed > maximum, !canDismiss && proposed < minimum) {
        case (true, _): maximum + CGFloat(rubberBand.offset(for: Double(proposed - maximum), dimension: dimension))
        case (false, true): max(0, minimum - CGFloat(rubberBand.offset(for: Double(minimum - proposed), dimension: dimension)))
        case (false, false): max(0, proposed)
        }
    }

    public func dimmingProgress(for extent: CGFloat) -> Double { maximum > 0 && extent.isFinite ? min(max(Double(extent / maximum), 0), 1) : 0 }

    public func nearest(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> DrawerExtent? { nearestStop(to: target, where: includes)?.detent }

    private func nearestStop(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> Stop? {
        let candidate = resolvedStops.filter { stop in includes(stop.extent) }.min { lhs, rhs in (abs(lhs.extent - target), lhs.extent) < (abs(rhs.extent - target), rhs.extent) }
        return candidate.map { stop in includes(selected.extent) && abs(selected.extent - target) <= abs(stop.extent - target) ? selected : stop }
    }

    public func resolveDragEnd(
        outwardOffset: CGFloat, outwardVelocity: CGFloat, canDismiss: Bool, canResize: Bool, dismissVelocity: CGFloat = PanelMetrics.standard.drawerDismissVelocity
    ) -> DrawerDragResolution {
        let current = visibleExtent(outwardOffset: outwardOffset, canDismiss: canDismiss)
        let velocity = outwardVelocity.isFinite ? outwardVelocity : 0
        let projected = current - CGFloat(QuarticMomentum(initialVelocity: Double(velocity)).totalOffset)
        let dismissDistance = OverlayGesture.defaultDismissThreshold
        let threshold = minimum - min(dismissDistance, minimum * 0.5)
        let crossesThreshold = current < minimum && min(current, projected) <= threshold
        let flicksPastMinimum = velocity >= dismissVelocity && current <= minimum + dismissDistance

        return switch (canDismiss && (crossesThreshold || flicksPastMinimum), canResize) {
        case (true, _): .dismiss(departureExtent: current, velocity: MotionScale.relativeVelocity(gestureVelocity: Double(-velocity), from: Double(current), to: 0))
        case (false, true):
            nearestStop(to: projected).map { target in
                .snap(detent: target.detent, velocity: MotionScale.relativeVelocity(gestureVelocity: Double(-velocity), from: Double(current), to: Double(target.extent)))
            } ?? .snap(detent: selected.detent, velocity: 0)
        case (false, false): .snap(detent: selected.detent, velocity: 0)
        }
    }

    private static func resolvedStops(_ detents: [DrawerExtent], in limit: CGFloat) -> [Stop] {
        detents.uniqued().compactMap { detent in detent.resolve(in: limit).map { Stop(detent: detent, extent: $0) } }
    }

    private static func inlineStops(_ detents: [DrawerExtent], limit: CGFloat, preferredDepth: CGFloat, allowsDismissal: Bool, insetStops: [Stop]) -> (CGFloat, [Stop]) {
        let full = resolvedStops(detents, in: limit)
        return switch full.minAndMax(by: { lhs, rhs in lhs.extent < rhs.extent }) {
        case let extrema? where extrema.min.extent < extrema.max.extent: (min(preferredDepth, extrema.min.extent * 0.5), full)
        case _ where allowsDismissal: (preferredDepth, insetStops.map { stop in Stop(detent: stop.detent, extent: stop.extent + preferredDepth) })
        default: (0, full)
        }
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

    public init(isAtScrollBoundary: Bool = true) { self.isAtScrollBoundary = isAtScrollBoundary }

    fileprivate init(_ geometry: ScrollGeometry, edge: Edge, layoutDirection: LayoutDirection) {
        let tolerance = Self.boundaryTolerance
        isAtScrollBoundary =
            switch (edge, layoutDirection) {
            case (.bottom, _): geometry.contentOffset.y + geometry.contentInsets.top <= tolerance
            case (.top, _):
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom <= geometry.containerSize.height + tolerance
                    || geometry.visibleRect.maxY >= geometry.contentSize.height + geometry.contentInsets.bottom - tolerance
            case (.trailing, .leftToRight), (.leading, .rightToLeft): geometry.contentOffset.x + geometry.contentInsets.leading <= tolerance
            case (.leading, .leftToRight), (.trailing, .rightToLeft):
                geometry.contentSize.width + geometry.contentInsets.leading + geometry.contentInsets.trailing <= geometry.containerSize.width + tolerance
                    || geometry.visibleRect.maxX >= geometry.contentSize.width + geometry.contentInsets.trailing - tolerance
            @unknown default: geometry.contentOffset.y + geometry.contentInsets.top <= tolerance
            }
    }

    public mutating func updateScrollGeometry(_ geometry: ScrollGeometry, edge: Edge, layoutDirection: LayoutDirection = .leftToRight) {
        self = Self(geometry, edge: edge, layoutDirection: layoutDirection)
    }

    public func canBeginDrawerDrag(outwardDelta: CGFloat) -> Bool { isAtScrollBoundary && outwardDelta > 0 }

    public func evaluateWheel(sample: WheelSample, sequence: WheelSequence<CGFloat>, outwardOffset: CGFloat, sign: CGFloat) -> (sequence: WheelSequence<CGFloat>, step: WheelStep, consumed: Bool)? {
        let delta = sample.delta * sign
        let next = sequence.receiving(sample, position: outwardOffset, advance: { (sample.startsSequence ? 0 : $0) + delta }, finalize: { $0 })
        return next.map { transition in
            let cancelled = sample.phase.contains(.cancelled)
            let tracking = !cancelled && transition.sequence.isDirect
            let step: WheelStep =
                switch (cancelled, tracking) {
                case (true, _): .cancel
                case (false, true): .update(outwardOffset: transition.position)
                case (false, false): .finish(outwardOffset: transition.position)
                }
            return (tracking ? transition.sequence : .idle, step, transition.consumed)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Drawer<Content: View>: View {
    private enum InputSource: Equatable {
        case grip
        case scrollContent
    }

    private enum Interaction: Equatable {
        case idle
        case pointer(source: InputSource, offset: CGFloat)
        case wheel(source: InputSource, sequence: WheelSequence<CGFloat>)
        case dismissing(extent: CGFloat, velocity: Double)

        var isTracking: Bool {
            switch self {
            case .pointer, .wheel: true
            case .idle, .dismissing: false
            }
        }

        func extent(in stops: DrawerStops, canDismiss: Bool, hasBegunDeparture: Bool) -> CGFloat {
            switch self {
            case .idle: stops.selected.extent
            case .pointer(_, let offset): stops.visibleExtent(outwardOffset: offset, canDismiss: canDismiss)
            case .wheel(_, let sequence): stops.visibleExtent(outwardOffset: sequence.pendingPosition ?? 0, canDismiss: canDismiss)
            case .dismissing(let extent, _): hasBegunDeparture ? 0 : extent
            }
        }
    }

    private struct AxisProjection: Equatable {
        let isVertical: Bool
        let gripEdge: CGRectEdge
        let sign: CGFloat

        init(edge: Edge, direction: LayoutDirection) {
            let projection: (Bool, CGRectEdge, CGFloat) =
                switch edge {
                case .top: (true, .maxYEdge, -1)
                case .bottom: (true, .minYEdge, 1)
                case .leading: (false, .maxXEdge, direction == .rightToLeft ? 1 : -1)
                case .trailing: (false, .minXEdge, direction == .rightToLeft ? -1 : 1)
                }
            (isVertical, gripEdge, sign) = projection
        }

        var wheelAxis: Axis { isVertical ? .vertical : .horizontal }
        var dragAxis: Drag.AxisLock { isVertical ? .vertical : .horizontal }

        func extent(of size: CGSize) -> CGFloat { isVertical ? size.height : size.width }
        func outward(_ velocity: CGVector) -> CGFloat { (isVertical ? velocity.dy : velocity.dx) * sign }
    }

    private struct Controls {
        let axis: AxisProjection
        let stops: DrawerStops
        let canResize: Bool
        let canDismiss: Bool

        var isInteractive: Bool { canResize || canDismiss }
    }

    @Environment(\.overlayContext) private var overlayContext
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    @State private var viewport: CGFloat = 0
    @State private var interaction = Interaction.idle
    @State private var scrollHandoff = DrawerScrollHandoff()
    @FocusState private var isGripFocused: Bool

    @Binding private var selection: DrawerExtent
    private let edge: Edge
    private let detents: [DrawerExtent]
    private let crossExtent: DrawerExtent
    private let preferredGripDepth: CGFloat?
    private let gripLabel: Text
    private let allowsScrollHandoff: Bool
    private let onDimmingChange: (@MainActor (Double) -> Void)?
    private let content: Content

    public init(
        detents: [DrawerExtent], selection: Binding<DrawerExtent>, gripLabel: Text, edge: Edge = .bottom, crossExtent: DrawerExtent = .fraction(1), gripDepth: CGFloat? = nil,
        allowsScrollHandoff: Bool = true, onDimmingChange: (@MainActor (Double) -> Void)? = nil, @ContentBuilder content: () -> Content
    ) {
        self.edge = edge
        self.detents = detents
        _selection = selection
        self.gripLabel = gripLabel
        self.crossExtent = crossExtent
        self.preferredGripDepth = gripDepth
        self.allowsScrollHandoff = allowsScrollHandoff
        self.onDimmingChange = onDimmingChange
        self.content = content()
    }

    public var body: some View {
        let axis = AxisProjection(edge: edge, direction: direction)
        let allowsDismissal = overlayContext?.allowsInteractiveDismissal == true
        let stops = DrawerStops(detents, selection: selection, limit: viewport, allowsDismissal: allowsDismissal, gripDepth: preferredGripDepth ?? theme.panels.drawerGripDepth)
        let acceptsInput =
            switch overlayContext?.phase {
            case nil, .presenting, .presented: isEnabled
            case .queued, .awaitingCloseVeto, .dismissing, .finished: false
            }
        let controls = Controls(axis: axis, stops: stops, canResize: acceptsInput && stops.canResize, canDismiss: acceptsInput && allowsDismissal && stops.limit > 0)
        let isDeparting = overlayContext?.phase.is(\.dismissing) == true
        let extent = interaction.extent(in: stops, canDismiss: controls.canDismiss, hasBegunDeparture: isDeparting)
        let vertical = axis.isVertical

        DrawerLayout(vertical: vertical, gripEdge: axis.gripEdge, crossExtent: crossExtent, stops: stops, extent: extent) {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true).onGeometryChange(for: CGFloat.self) { proxy in
                vertical ? proxy.size.height : proxy.size.width
            } action: { length in
                viewport = length
            }
            bodyContainer(controls).accessibilityHidden(extent <= stops.gripDepth)
            gripperView(controls).accessibilityHidden(extent == 0 || !controls.isInteractive)
        }.surface(.panel, in: theme.surfaceShape(.panel)).onGeometryChange(for: Double.self) { proxy in
            stops.dimmingProgress(for: vertical ? proxy.size.height : proxy.size.width)
        } action: { progress in
            overlayContext?.backdropProgress = progress
            onDimmingChange?(progress)
        }.onChange(of: controls.isInteractive ? axis : nil) {
            switch interaction {
            case .pointer, .wheel: interaction = .idle
            case .idle, .dismissing: break
            }
        }.onChange(of: overlayContext?.phase) { previous, current in
            switch (previous, current, interaction) {
            case (.awaitingCloseVeto, .presented, .dismissing), (.awaitingCloseVeto, .presenting, .dismissing): interaction = .idle
            default: break
            }
        }.onDisappear {
            interaction = .idle
            switch overlayContext?.phase {
            case .presenting, .presented, .awaitingCloseVeto: overlayContext?.backdropProgress = 1
            case .queued, .dismissing, .finished, nil: break
            }
        }.trackingMotionVelocity(interaction.isTracking).transaction(value: extent) { transaction in
            let inherited = transaction.animation
            let animation: Animation? =
                switch interaction {
                case .pointer, .wheel: nil
                case .dismissing(_, let velocity) where isDeparting: springAnimation(initialVelocity: velocity)
                case .idle, .dismissing: inherited ?? springAnimation()
                }
            transaction.animation = transaction.disablesAnimations ? inherited : motionPolicy.resolve(animation, reducedAnimation: theme.motion.reducedCrossfadeAnimation)
        }
    }

    private func bodyContainer(_ controls: Controls) -> some View {
        VStack(spacing: 0) { content }.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).clipped().contentShape(.interaction, .rect).onScrollGeometryChange(
            for: DrawerScrollHandoff.self, of: { DrawerScrollHandoff($0, edge: edge, layoutDirection: direction) }, action: { _, boundary in scrollHandoff = boundary }
        ).onRoutedWheel { wheel($0, source: .scrollContent, controls: controls) }.pointerDrag(
            Drag.Configuration(minimumDistance: 6, axisLock: controls.axis.dragAxis, isCancellableByScrollGesture: false), isEnabled: allowsScrollHandoff && controls.isInteractive,
            shouldBegin: { _ in scrollHandoff.isAtScrollBoundary }, onTransition: { drag($0, source: .scrollContent, controls: controls) })
    }

    private func gripperView(_ controls: Controls) -> some View {
        let vertical = controls.axis.isVertical
        let gripLength = theme.panels.drawerGripLength
        let gripThickness = theme.panels.drawerGripThickness
        return Color.clear.overlay {
            Capsule().fill(theme.colors.secondary).frame(maxWidth: vertical ? gripLength : gripThickness, maxHeight: vertical ? gripThickness : gripLength).allowsHitTesting(false)
        }.contentShape(.interaction, .rect).pointerStyle(controls.canResize ? (vertical ? .rowResize : .columnResize) : nil).focusable(controls.isInteractive).focused($isGripFocused)
            .focusEffectDisabled().focusVisibleRing(isFocused: isGripFocused, tier: .pill).onKeyPress(
                keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .escape], phases: [.down, .repeat]
            ) { press in handleGripKey(press, controls: controls) }.onRoutedWheel { wheel($0, source: .grip, controls: controls) }.pointerDrag(
                Drag.Configuration(axisLock: controls.axis.dragAxis), isEnabled: controls.isInteractive
            ) { transition in drag(transition, source: .grip, controls: controls) }.layoutDirectionBehavior(.fixed).allowsHitTesting(controls.isInteractive).accessibilityRepresentation {
                let dismiss = (controls.canDismiss ? overlayContext : nil).map { context in
                    Button {
                        context.dismiss(reason: .gesture)
                    } label: {
                        Text("Dismiss", bundle: .module)
                    }
                }
                let stops = controls.stops
                switch (controls.canResize, controls.canDismiss) {
                case (true, _):
                    gripLabel.accessibilityValue(Text(Double(stops.limit > 0 ? stops.selected.extent / stops.limit : 0), format: .percent.precision(.fractionLength(0)))).accessibilityAdjustableAction
                    { change in
                        let constraint: (CGFloat) -> Bool =
                            switch change {
                            case .increment: { $0 > stops.selected.extent }
                            case .decrement: { $0 < stops.selected.extent }
                            @unknown default: { _ in false }
                            }
                        switch stops.nearest(to: stops.selected.extent, where: constraint) {
                        case let target?: selection = target
                        case nil: break
                        }
                    }.accessibilityActions { dismiss }
                case (false, true): dismiss
                case (false, false): EmptyView()
                }
            }
    }

    private func handleGripKey(_ press: KeyPress, controls: Controls) -> KeyPress.Result {
        switch (controls.isInteractive && press.modifiers.isDisjoint(with: [.command, .control, .option]), press.key) {
        case (true, .escape) where controls.canDismiss:
            overlayContext?.dismiss(reason: .gesture)
            return .handled
        case (true, .home) where controls.canResize:
            switch controls.stops.resolvedStops.min(by: { lhs, rhs in lhs.extent < rhs.extent })?.detent {
            case let target?:
                selection = target
                return .handled
            case nil: return .ignored
            }
        case (true, .end) where controls.canResize:
            switch controls.stops.resolvedStops.max(by: { lhs, rhs in lhs.extent < rhs.extent })?.detent {
            case let target?:
                selection = target
                return .handled
            case nil: return .ignored
            }
        case (true, let key) where controls.canResize:
            let stepDirection: Int? =
                switch (edge, direction, key) {
                case (.bottom, _, .upArrow), (.top, _, .downArrow): 1
                case (.bottom, _, .downArrow), (.top, _, .upArrow): -1
                case (.leading, .leftToRight, .rightArrow), (.leading, .rightToLeft, .leftArrow), (.trailing, .leftToRight, .leftArrow), (.trailing, .rightToLeft, .rightArrow): 1
                case (.leading, .leftToRight, .leftArrow), (.leading, .rightToLeft, .rightArrow), (.trailing, .leftToRight, .rightArrow), (.trailing, .rightToLeft, .leftArrow): -1
                default: nil
                }
            switch stepDirection {
            case let delta?:
                let stops = controls.stops
                let constraint: (CGFloat) -> Bool = delta > 0 ? { $0 > stops.selected.extent } : { $0 < stops.selected.extent }
                switch stops.nearest(to: stops.selected.extent, where: constraint) {
                case let target?:
                    selection = target
                    return .handled
                case nil: return .ignored
                }
            case nil: return .ignored
            }
        default: return .ignored
        }
    }

    private func wheel(_ delivery: WheelDelivery, source: InputSource, controls: Controls) -> Bool {
        switch delivery {
        case .packet(let packet, _, _, let onset) where controls.isInteractive && (source == .grip || allowsScrollHandoff):
            let sample = WheelSample(packet, axis: controls.axis.wheelAxis, startsSequence: onset != nil)
            let sequence: WheelSequence<CGFloat>? =
                switch interaction {
                case .wheel(let owner, let active) where owner == source: active
                case .idle where source == .grip || scrollHandoff.canBeginDrawerDrag(outwardDelta: sample.delta * controls.axis.sign): .idle
                default: nil
                }
            let next = sequence.flatMap { scrollHandoff.evaluateWheel(sample: sample, sequence: $0, outwardOffset: $0.pendingPosition ?? 0, sign: controls.axis.sign) }
            switch next {
            case let transition?:
                switch transition.step {
                case .update: interaction = .wheel(source: source, sequence: transition.sequence)
                case .finish(let offset): finishGesture(offset: offset, velocity: 0, controls: controls)
                case .cancel: interaction = .idle
                }
                return transition.consumed
            case nil: return false
            }
        case .interrupted, .packet:
            switch interaction {
            case .wheel(let owner, _) where owner == source: interaction = .idle
            default: break
            }
            return false
        }
    }

    private func drag(_ transition: Drag.Transition, source: InputSource, controls: Controls) {
        let outward = transition.sample.map { sample in controls.axis.extent(of: sample.translation) * controls.axis.sign }
        let canContinue = controls.isInteractive && (source == .grip || allowsScrollHandoff)
        switch (transition.phase, interaction, outward) {
        case (.active, .pointer(let owner, _), let offset?) where canContinue && owner == source: interaction = .pointer(source: source, offset: offset)
        case (.active, .idle, let offset?) where canContinue && (source == .grip || scrollHandoff.canBeginDrawerDrag(outwardDelta: offset)): interaction = .pointer(source: source, offset: offset)
        case (.ended, .pointer(let owner, _), let offset?) where canContinue && owner == source:
            finishGesture(offset: offset, velocity: transition.sample.map { sample in controls.axis.outward(sample.velocity) } ?? 0, controls: controls)
        case (.ended, .idle, let offset?) where canContinue && source == .grip:
            finishGesture(offset: offset, velocity: transition.sample.map { sample in controls.axis.outward(sample.velocity) } ?? 0, controls: controls)
        case (.cancelled, .pointer(let owner, _), _) where owner == source: interaction = .idle
        default: break
        }
    }

    private func finishGesture(offset: CGFloat, velocity: CGFloat, controls: Controls) {
        switch controls.stops.resolveDragEnd(
            outwardOffset: offset, outwardVelocity: velocity, canDismiss: controls.canDismiss, canResize: controls.canResize, dismissVelocity: theme.panels.drawerDismissVelocity)
        {
        case .snap(let detent, let velocity):
            let animation = motionPolicy.resolve(springAnimation(initialVelocity: velocity), reducedAnimation: theme.motion.reducedCrossfadeAnimation)
            withAnimation(animation) {
                interaction = .idle
                selection = detent
            }
        case .dismiss(let extent, let velocity):
            interaction = .dismissing(extent: extent, velocity: velocity)
            overlayContext?.dismiss(reason: .gesture)
        }
    }

    private func springAnimation(initialVelocity: Double = 0) -> Animation? { theme.motion.spring(for: .snappy).map { Animation.ballisticSpring($0, initialVelocity: initialVelocity) } }
}

@Animatable private struct DrawerLayout: Layout {
    let vertical: Bool
    let gripEdge: CGRectEdge
    let crossExtent: DrawerExtent
    let stops: DrawerStops
    var extent: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let available = availableSize(proposal, content: subviews.dropFirst().first)
        let limit = vertical ? available.height : available.width
        let cross = vertical ? available.width : available.height
        let breadth = crossExtent.resolve(in: cross) ?? cross
        let visible = stops.limit == limit ? min(limit, max(0, extent)) : stops.resolved(in: limit).selected.extent
        return vertical ? CGSize(width: breadth, height: visible) : CGSize(width: visible, height: breadth)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let content = subviews.dropFirst().first
        let grip = subviews.dropFirst(2).first
        let available = availableSize(proposal, content: content)
        let limit = vertical ? available.height : available.width
        let depth = min(stops.resolved(in: limit).gripDepth, vertical ? bounds.height : bounds.width)
        let (gripFrame, contentFrame) = bounds.divided(atDistance: depth, from: gripEdge)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(available))
        content?.place(at: contentFrame.origin, anchor: .topLeading, proposal: ProposedViewSize(contentFrame.size))
        grip?.place(at: gripFrame.origin, anchor: .topLeading, proposal: ProposedViewSize(gripFrame.size))
    }

    private func availableSize(_ proposal: ProposedViewSize, content: LayoutSubview?) -> CGSize {
        let width = proposal.width.flatMap { length in length.isFinite && length >= 0 ? length : nil }
        let height = proposal.height.flatMap { length in length.isFinite && length >= 0 ? length : nil }
        let ideal = width == nil || height == nil ? content?.sizeThatFits(.unspecified) ?? .zero : .zero
        return CGSize(width: width ?? (ideal.width.isFinite ? ideal.width : 0), height: height ?? (ideal.height.isFinite ? ideal.height : 0))
    }
}
