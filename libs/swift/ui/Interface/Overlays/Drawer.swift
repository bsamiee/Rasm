internal import Algorithms
internal import AppKit
internal import CasePaths
public import Foundation
internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct DrawerStyle: Sendable {
    public var edge: Edge = .bottom
    public var crossExtent: Extent = .fraction(1)
    public var surface: SurfaceStyle.Tier? = .panel
    public var corners: CornerRadii.Tier = .panel
    public var gripDepth: CGFloat?
    public var gripSize: CGSize?
    public var gripColor: AdaptiveColor?
    public var gripCorners: CornerRadii.Tier = .capsule
    public var gripDrag: Drag.Configuration?
    public var contentDrag: Drag.Configuration?
    public var allowsScrollHandoff: Bool = true
    public var rubberBand: RubberBand?
    public var spring: Spring?
}

@CasePathable private enum DrawerInteraction: Equatable {
    case idle
    case interrupted(InputSource)
    case pointer(source: InputSource, offset: CGFloat)
    case wheel(source: InputSource, sequence: WheelSequence<CGFloat>)
    case dismissing(extent: CGFloat, velocity: Double)

    enum InputSource: Equatable {
        case grip
        case scrollContent
    }

    struct Controls {
        let edge: Edge
        let stops: DrawerStops
        let canResize: Bool
        let canDismiss: Bool

        let handoff: DrawerScrollHandoff
        let allowsHandoff: Bool
        let dismissVelocity: CGFloat
        let dismissDistance: CGFloat
        let motion: Motion

        var isInteractive: Bool { canResize || canDismiss }
        var sign: CGFloat { edge.outwardNormal.dx + edge.outwardNormal.dy }
        var dragAxis: Drag.AxisLock { edge.oriented(Drag.AxisLock.horizontal, .vertical).0 }

        func accepts(_ source: InputSource) -> Bool { isInteractive && (source == .grip || allowsHandoff) }
        func canBegin(_ source: InputSource, at delta: CGFloat) -> Bool { source == .grip || handoff.canBeginDrawerDrag(outwardDelta: delta) }

        func resolve(_ offset: CGFloat, velocity: CGFloat = 0) -> DrawerDragResolution {
            stops.resolveDragEnd(
                outwardOffset: offset, outwardVelocity: velocity, canDismiss: canDismiss, canResize: canResize, dismissVelocity: dismissVelocity, dismissDistance: dismissDistance, motion: motion)
        }
    }

    struct PullContext: Equatable {
        let edge: Edge?
        let owner: Overlay.Presentation?
        let selection: Extent
        let stop: DrawerStops.Stop
        let allowsScrollHandoff: Bool
    }

    var isTracking: Bool { self.is(\.pointer) || self.is(\.wheel) }

    func reconciling(_ prior: PullContext, with current: PullContext) -> Self {
        let moved = prior.owner !== current.owner
        let changed = moved || prior.edge != current.edge || prior.selection != current.selection || prior.stop != current.stop
        return switch self {
        case .pointer(let source, _) where changed || source == .scrollContent && !current.allowsScrollHandoff: .interrupted(source)
        case .wheel(let source, _) where changed || source == .scrollContent && !current.allowsScrollHandoff: .idle
        case .dismissing where moved: .idle
        case .idle, .pointer, .wheel, .dismissing, .interrupted: self
        }
    }

    func receiving(_ delivery: WheelDelivery, from source: InputSource, in controls: Controls) -> (Self, DrawerDragResolution?, Bool) {
        switch delivery {
        case .packet(let packet, _, _, let onset) where controls.accepts(source):
            let sample = WheelSample(packet, axis: controls.edge.axis, startsSequence: onset != nil)
            let sequence: WheelSequence<CGFloat>? =
                switch self {
                case .wheel(source, let active): active
                case .idle where onset != nil && !sample.isMomentum && controls.canBegin(source, at: sample.delta * controls.sign): .idle
                case .idle, .wheel, .pointer, .interrupted, .dismissing: nil
                }
            return sequence.flatMap { controls.handoff.evaluateWheel(sample: sample, sequence: $0, sign: controls.sign) }.map { change in
                switch change.step {
                case .update: (.wheel(source: source, sequence: change.sequence), nil, change.consumed)
                case .finish(let offset): (self, controls.resolve(offset), change.consumed)
                case .cancel: (.idle, nil, change.consumed)
                }
            } ?? (self, nil, false)
        case .packet, .interrupted: return (self[case: \.wheel]?.source == source ? .idle : self, nil, false)
        }
    }

    func receiving(_ transition: Drag.Transition, from source: InputSource, in controls: Controls) -> (Self, DrawerDragResolution?, Bool) {
        let translation = transition.sample?.translation ?? .zero
        let offset = controls.edge.outward(CGVector(dx: translation.width, dy: translation.height))
        let accepts: Bool =
            switch self {
            case .idle: controls.canBegin(source, at: offset)
            case .pointer(let owner, _): source == owner
            case .interrupted, .wheel, .dismissing: false
            }
        let admitted = accepts && controls.accepts(source)
        return switch (transition.phase, self) {
        case (.active, _) where admitted: (.pointer(source: source, offset: offset), nil, true)
        case (.active, .idle): (.interrupted(source), nil, false)
        case (.ended, _) where admitted: (self, controls.resolve(offset, velocity: transition.sample.map { controls.edge.outward($0.velocity) } ?? 0), true)
        case (.ended, .interrupted(source)), (.cancelled, .interrupted(source)), (.cancelled, .pointer(source, _)), (.ended, .pointer(source, _)): (.idle, nil, false)
        case (.idle, _), (.pending, _), (.active, _), (.ended, _), (.cancelled, _): (self, nil, false)
        }
    }

    func extent(in stops: DrawerStops, canDismiss: Bool, hasBegunDeparture: Bool) -> CGFloat {
        switch self {
        case .idle, .interrupted: stops.selected.extent
        case .pointer(_, let offset): stops.visibleExtent(outwardOffset: offset, canDismiss: canDismiss)
        case .wheel(_, let sequence): stops.visibleExtent(outwardOffset: sequence.pendingPosition ?? 0, canDismiss: canDismiss)
        case .dismissing(let extent, _): hasBegunDeparture ? 0 : extent
        }
    }
}

public struct Drawer<Content: View>: View {
    @Environment(\.overlayPresentation) private var presentation
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.theme) private var theme

    @State private var measured = CGSize.zero
    @State private var interaction = DrawerInteraction.idle
    @State private var scrollHandoff = DrawerScrollHandoff()

    @FocusState private var isGripFocused: Bool

    @Binding private var selection: Extent

    private let style: DrawerStyle
    private let detents: [Extent]
    private let gripLabel: Text
    private let onDimmingChange: (@MainActor (Double) -> Void)?
    private let content: Content

    public init(
        detents: [Extent], selection: Binding<Extent>, gripLabel: Text, style: DrawerStyle = .init(), onDimmingChange: (@MainActor (Double) -> Void)? = nil, @ContentBuilder content: () -> Content
    ) {
        self.style = style
        self.detents = detents
        _selection = selection
        self.gripLabel = gripLabel
        self.onDimmingChange = onDimmingChange
        self.content = content()
    }

    public var body: some View {
        let edge = style.edge
        let allowsDismissal = presentation?.overlay.allowsInteractiveDismissal == true
        let (limit, contentLength) = edge.oriented(measured.width, measured.height)
        let stops = DrawerStops(
            detents, selection: selection, limit: limit, content: contentLength.positiveFinite, allowsDismissal: allowsDismissal, gripDepth: style.gripDepth ?? theme.panels.drawerGripDepth,
            rubberBand: style.rubberBand ?? presentation?.overlay.swipe?.rubberBand ?? .standard)
        let acceptsInput = isEnabled && presentation?.phase.isLive != false && presentation?.phase.confirmingClose == nil
        let controls = DrawerInteraction.Controls(
            edge: edge.physical(in: direction), stops: stops, canResize: acceptsInput && stops.canResize, canDismiss: acceptsInput && allowsDismissal && stops.limit > 0, handoff: scrollHandoff,
            allowsHandoff: style.allowsScrollHandoff, dismissVelocity: theme.panels.drawerDismissVelocity, dismissDistance: presentation?.overlay.swipe?.distance ?? theme.panels.drawerDismissDistance,
            motion: theme.motion)
        let isDeparting = presentation?.phase.is(\.dismissing) == true
        let extent = interaction.extent(in: stops, canDismiss: controls.canDismiss, hasBegunDeparture: isDeparting)
        let context = DrawerInteraction.PullContext(
            edge: controls.isInteractive ? controls.edge : nil, owner: presentation, selection: selection, stop: stops.selected, allowsScrollHandoff: style.allowsScrollHandoff)

        DrawerLayout(edge: edge, crossExtent: style.crossExtent, stops: stops, extent: extent) {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true).onGeometryChange(for: CGSize.self, of: \.size) { size in measured = size }
            bodyContainer(controls).accessibilityHidden(extent <= stops.gripDepth)
            gripperView(controls).accessibilityHidden(extent == 0 || !controls.isInteractive)
        }.surface(style.surface, in: theme.surfaceShape(style.corners)).onGeometryChange(for: Double.self) { proxy in
            stops.dimmingProgress(for: edge.oriented(proxy.size.width, proxy.size.height).0)
        } action: { progress in
            presentation?.backdropOpacity = progress
            onDimmingChange?(progress)
        }.onChange(of: presentation) { prior, current in
            prior?.backdropOpacity = 1
            current?.backdropOpacity = stops.dimmingProgress(for: stops.selected.extent)
        }.onChange(of: context) { prior, current in interaction = interaction.reconciling(prior, with: current) }.onChange(of: presentation?.phase) { previous, current in
            interaction = previous?.confirmingClose != nil && current?.isLive == true && !interaction.isTracking ? .idle : interaction
        }.onDisappear {
            interaction = .idle
            switch presentation?.phase {
            case .presenting, .presented, .confirmingClose: presentation?.backdropOpacity = 1
            case nil, .queued, .dismissing, .finished: return
            }
        }.transaction { transaction in transaction.tracksVelocity = interaction.isTracking }.transaction(value: extent) { transaction in
            let inherited = transaction.animation
            let animation: Animation? =
                switch interaction {
                case .pointer, .wheel: nil
                case .dismissing(_, let velocity) where isDeparting: springAnimation(initialVelocity: velocity)
                case .idle, .interrupted, .dismissing: inherited ?? springAnimation()
                }
            transaction.animation = transaction.disablesAnimations ? inherited : theme.motion.animation(.custom(animation), policy: motionPolicy, fallback: .cut)
        }
    }

    // --- [PARTS]

    private func bodyContainer(_ controls: DrawerInteraction.Controls) -> some View {
        let handsOff = style.allowsScrollHandoff && controls.isInteractive
        return SettledLayout(edge: style.edge, stops: controls.stops, pixelLength: pixelLength) {
            VStack(spacing: 0) { content }.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }.clipped().contentShape(.interaction, .rect).onScrollGeometryChange(
            for: DrawerScrollHandoff.self, of: { DrawerScrollHandoff($0, edge: style.edge, layoutDirection: direction, tolerance: pixelLength) }, action: { _, boundary in scrollHandoff = boundary }
        ).onRoutedWheel(isEnabled: handsOff) { apply(interaction.receiving($0, from: .scrollContent, in: controls)) }.pointerDrag(
            style.contentDrag ?? .init(minimumDistance: theme.panels.drawerScrollHandoffDistance, axisLock: controls.dragAxis, isCancellableByScrollGesture: false), isEnabled: handsOff,
            shouldBegin: { _ in scrollHandoff.isAtScrollBoundary }, onTransition: { apply(interaction.receiving($0, from: .scrollContent, in: controls)) })
    }

    private func gripperView(_ controls: DrawerInteraction.Controls) -> some View {
        let resize = controls.edge.oriented(PointerStyle.columnResize, .rowResize).0
        let grip = style.gripSize ?? theme.panels.drawerGripSize
        let (width, height) = controls.edge.oriented(grip.height, grip.width)
        return Color.clear.overlay { theme.surfaceShape(style.gripCorners).fill(style.gripColor ?? theme.colors.secondary).frame(maxWidth: width, maxHeight: height).allowsHitTesting(false) }
            .contentShape(.interaction, .rect).pointerStyle(controls.canResize ? resize : nil).focusable(controls.isInteractive, interactions: controls.canResize ? .edit : .activate).focused(
                $isGripFocused
            ).focusEffectDisabled().focusVisibleRing(isFocused: isGripFocused, tier: style.gripCorners).onKeyPress(
                keys: KeyEquivalent.arrows.union([.home, .end, .return, .space]), phases: [.down, .repeat]
            ) { press in handleGripKey(press, controls: controls) }.onRoutedWheel(isEnabled: controls.isInteractive) { apply(interaction.receiving($0, from: .grip, in: controls)) }.pointerDrag(
                style.gripDrag ?? .init(axisLock: controls.dragAxis), isEnabled: controls.isInteractive
            ) { transition in apply(interaction.receiving(transition, from: .grip, in: controls)) }.layoutDirectionBehavior(.fixed).allowsHitTesting(controls.isInteractive).accessibilityRepresentation
        {
            let dismiss = (controls.canDismiss ? presentation : nil).map { context in Button(.dismiss) { context.dismiss(.gesture) } }
            let stops = controls.stops
            switch (controls.canResize, controls.canDismiss) {
            case (true, _):
                gripLabel.accessibilityValue(Text(Double(stops.selected.extent / stops.limit), format: .percent.precision(.fractionLength(0)))).accessibilityAdjustableAction { change in
                    selection = stops.adjacent(change) ?? selection
                }.accessibilityActions { dismiss }
            case (false, true): dismiss.accessibilityLabel(gripLabel)
            case (false, false): EmptyView()
            }
        }
    }

    // --- [INPUT]

    private func handleGripKey(_ press: KeyPress, controls: DrawerInteraction.Controls) -> KeyPress.Result {
        let stops = controls.stops
        let pointed = press.key.edge(in: .leftToRight)
        let target: Extent?
        switch press.key {
        case _ where !controls.canResize && controls.canDismiss && press.phase == .down && press.heldModifiers.isEmpty && (press.key == .space || press.key == .return):
            presentation?.dismiss(.gesture)
            return .handled
        case _ where !controls.canResize || !press.heldModifiers.isSubset(of: .shift): return .ignored
        case .home: target = stops.nearest(to: stops.minimum)
        case .end: target = stops.nearest(to: stops.maximum)
        case _ where pointed == controls.edge.opposite: target = stops.adjacent(.increment)
        case _ where pointed == controls.edge: target = stops.adjacent(.decrement)
        default: return .ignored
        }
        return target.map { detent in
            selection = detent
            return .handled
        } ?? .ignored
    }

    @discardableResult private func apply(_ step: (interaction: DrawerInteraction, resolution: DrawerDragResolution?, consumed: Bool)) -> Bool {
        switch step.resolution {
        case nil: interaction = step.interaction
        case .snap(let detent, let velocity):
            let animation = theme.motion.animation(.custom(springAnimation(initialVelocity: velocity)), policy: motionPolicy, fallback: .cut)
            withAnimation(animation) {
                interaction = .idle
                selection = detent
            }
        case .dismiss(let extent, let velocity):
            interaction = .dismissing(extent: extent, velocity: velocity)
            presentation?.dismiss(.gesture)
        }
        return step.consumed
    }

    private func springAnimation(initialVelocity: Double = 0) -> Animation { .interpolatingSpring(style.spring ?? theme.motion.snappy, initialVelocity: initialVelocity) }
}

enum DrawerDragResolution: Equatable, Sendable {
    case snap(detent: Extent, velocity: Double)
    case dismiss(departureExtent: CGFloat, velocity: Double)
}

struct DrawerStops: Equatable, Sendable {
    struct Stop: Equatable, Sendable {
        let detent: Extent
        let extent: CGFloat
    }

    let limit: CGFloat
    let gripDepth: CGFloat
    let resolvedStops: [Stop]
    let selected: Stop
    let minimum: CGFloat
    let maximum: CGFloat
    let canResize: Bool

    private let detents: [Extent]
    private let selection: Extent
    private let preferredGripDepth: CGFloat
    private let allowsDismissal: Bool
    private let rubberBand: RubberBand

    init(
        _ detents: [Extent], selection: Extent, limit: CGFloat, content: CGFloat? = nil, allowsDismissal: Bool, gripDepth: CGFloat = PanelMetrics().drawerGripDepth, rubberBand: RubberBand = .standard
    ) {
        let safeLimit = limit.positiveFinite ?? 0
        self.detents = detents
        self.selection = selection
        self.preferredGripDepth = gripDepth.nonnegativeFinite ?? PanelMetrics().drawerGripDepth
        self.allowsDismissal = allowsDismissal
        self.rubberBand = rubberBand
        self.limit = safeLimit

        let preferredDepth = min(preferredGripDepth, safeLimit * 0.5)
        lazy var insetStops = Self.resolvedStops(detents, in: safeLimit - preferredDepth, content: content).map { Stop(detent: $0.detent, extent: $0.extent + preferredDepth) }
        let candidates: [(depth: CGFloat?, stops: () -> [Stop])] = [
            (preferredDepth, { insetStops }), (nil, { Self.resolvedStops(detents, in: safeLimit, content: content.map { $0 + preferredDepth }) })
        ]
        let grip: (depth: CGFloat, stops: [Stop]) =
            candidates.firstNonNil { inset, resolve -> (CGFloat, [Stop])? in
                let stops = resolve()
                return stops.minAndMax { $0.extent < $1.extent }.flatMap { bounds in
                    let depth = inset ?? min(preferredDepth, bounds.min.extent * 0.5)
                    return bounds.min.extent < bounds.max.extent ? (depth, stops) : nil
                }
            } ?? (allowsDismissal ? (preferredDepth, insetStops) : (0, Self.resolvedStops(detents, in: safeLimit, content: content)))
        self.gripDepth = grip.depth
        resolvedStops = grip.stops
        let bounds = grip.stops.minAndMax { lhs, rhs in lhs.extent < rhs.extent }
        minimum = bounds?.min.extent ?? safeLimit
        maximum = bounds?.max.extent ?? safeLimit
        canResize = minimum < maximum
        selected = grip.stops.first { $0.detent == selection } ?? bounds?.min ?? Stop(detent: .fraction(1), extent: minimum)
    }

    var measuresContent: Bool { detents.contains(.content) }

    func resolved(in limit: CGFloat, content: CGFloat?) -> Self {
        limit == self.limit ? self : Self(detents, selection: selection, limit: limit, content: content, allowsDismissal: allowsDismissal, gripDepth: preferredGripDepth, rubberBand: rubberBand)
    }

    func settledExtent(covering extent: CGFloat, tolerance: CGFloat = 0.5) -> CGFloat { resolvedStops.lazy.map(\.extent).filter { stop in stop + tolerance >= extent }.min() ?? maximum }

    func visibleExtent(outwardOffset: CGFloat, canDismiss: Bool) -> CGFloat {
        let proposed = selected.extent - (outwardOffset.isFinite ? outwardOffset : 0)
        let range = Double(canDismiss ? 0 : minimum)...Double(maximum)
        return max(0, rubberBand.clampedOffset(proposed, within: range, dimension: max(1, limit)))
    }

    func dimmingProgress(for extent: CGFloat) -> Double { maximum > 0 && extent.isFinite ? min(max(Double(extent / maximum), 0), 1) : 0 }

    func nearest(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> Extent? { nearestStop(to: target, where: includes)?.detent }

    func adjacent(_ direction: AccessibilityAdjustmentDirection) -> Extent? {
        switch direction {
        case .increment: nearest(to: selected.extent) { $0 > selected.extent }
        case .decrement: nearest(to: selected.extent) { $0 < selected.extent }
        @unknown default: nil
        }
    }

    func resolveDragEnd(
        outwardOffset: CGFloat, outwardVelocity: CGFloat, canDismiss: Bool, canResize: Bool, dismissVelocity: CGFloat = PanelMetrics().drawerDismissVelocity,
        dismissDistance: CGFloat = PanelMetrics().drawerDismissDistance, motion: Motion = .init()
    ) -> DrawerDragResolution {
        let current = visibleExtent(outwardOffset: outwardOffset, canDismiss: canDismiss)
        let velocity = outwardVelocity.isFinite ? outwardVelocity : 0
        let projected = current - CGFloat(QuarticMomentum(initialVelocity: Double(velocity), deceleration: motion.momentumDeceleration, maxDuration: motion.maximumMomentumDuration).totalOffset)
        let threshold = minimum - min(dismissDistance, minimum * 0.5)
        let crossesThreshold = current < minimum && min(current, projected) <= threshold
        let flicksPastMinimum = velocity >= dismissVelocity && current <= minimum + dismissDistance

        func relative(to target: CGFloat) -> Double { Motion.relativeVelocity(gestureVelocity: Double(-velocity), from: Double(current), to: Double(target)) }
        let target = canResize ? nearestStop(to: projected) : nil
        return canDismiss && (crossesThreshold || flicksPastMinimum)
            ? .dismiss(departureExtent: current, velocity: relative(to: 0)) : target.map { .snap(detent: $0.detent, velocity: relative(to: $0.extent)) } ?? .snap(detent: selected.detent, velocity: 0)
    }

    private func nearestStop(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> Stop? {
        func rank(_ stop: Stop) -> (CGFloat, Int, CGFloat) { (abs(stop.extent - target), stop == selected ? 0 : 1, stop.extent) }
        return resolvedStops.min { lhs, rhs in includes(lhs.extent) && (!includes(rhs.extent) || rank(lhs) < rank(rhs)) }.flatMap { includes($0.extent) ? $0 : nil }
    }

    private static func resolvedStops(_ detents: [Extent], in limit: CGFloat, content: CGFloat?) -> [Stop] {
        detents.uniqued().compactMap { detent in detent.resolve(in: limit, content: content).map { Stop(detent: detent, extent: $0) } }
    }
}

struct DrawerScrollHandoff: Equatable, Sendable {
    enum WheelStep: Equatable, Sendable {
        case update(outwardOffset: CGFloat)
        case finish(outwardOffset: CGFloat)
        case cancel
    }

    private(set) var isAtScrollBoundary: Bool

    init(isAtScrollBoundary: Bool = true) { self.isAtScrollBoundary = isAtScrollBoundary }

    init(_ geometry: ScrollGeometry, edge: Edge, layoutDirection: LayoutDirection = .leftToRight, tolerance: CGFloat = 0.5) {
        isAtScrollBoundary = geometry.distance(to: edge.opposite, layoutDirection: layoutDirection) <= tolerance
    }

    func canBeginDrawerDrag(outwardDelta: CGFloat) -> Bool { isAtScrollBoundary && outwardDelta > 0 }

    func evaluateWheel(sample: WheelSample, sequence: WheelSequence<CGFloat>, outwardOffset: CGFloat? = nil, sign: CGFloat) -> (sequence: WheelSequence<CGFloat>, step: WheelStep, consumed: Bool)? {
        sequence.accumulating(sample, from: outwardOffset, sign: sign).map { transition in
            let cancelled = sample.phase.contains(.cancelled)
            let tracking = !cancelled && transition.sequence.isDirect
            let pending: WheelStep = tracking ? .update(outwardOffset: transition.position) : .finish(outwardOffset: transition.position)
            let step: WheelStep = cancelled ? .cancel : pending
            return (tracking ? transition.sequence : .idle, step, transition.consumed)
        }
    }
}

private struct SettledLayout: Layout {
    let edge: Edge
    let stops: DrawerStops
    let pixelLength: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let ideal = proposal.width == nil || proposal.height == nil ? subviews.first?.sizeThatFits(proposal) ?? .zero : .zero
        return proposal.replacingUnspecifiedDimensions(by: ideal)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let (length, breadth) = edge.oriented(bounds.width, bounds.height)
        let settled = stops.limit > 0 ? stops.settledExtent(covering: length + stops.gripDepth, tolerance: pixelLength) - stops.gripDepth : length
        subviews.first?.place(at: bounds.point(at: edge.opposite.unitPoint), anchor: edge.opposite.unitPoint, proposal: edge.proposal(length: max(0, settled), breadth: breadth))
    }
}

@Animatable private struct DrawerLayout: Layout {
    let edge: Edge
    let crossExtent: Extent
    let stops: DrawerStops
    var extent: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let room = room(proposal, content: subviews.dropFirst().first)
        let visible = stops.limit == room.limit ? min(room.limit, max(0, extent)) : stops.resolved(in: room.limit, content: room.content).selected.extent
        let (width, height) = edge.oriented(visible, room.breadth)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let content = subviews.dropFirst().first
        let room = room(proposal, content: content)
        let (visible, breadth) = edge.oriented(bounds.width, bounds.height)
        let depth = min(stops.resolved(in: room.limit, content: room.content).gripDepth, visible)
        let (start, anchor) = (bounds.point(at: edge.opposite.unitPoint), edge.opposite.unitPoint)
        let inner = CGPoint(x: start.x + edge.outwardNormal.dx * depth, y: start.y + edge.outwardNormal.dy * depth)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: edge.proposal(length: room.limit, breadth: room.content ?? 0))
        content?.place(at: inner, anchor: anchor, proposal: edge.proposal(length: visible - depth, breadth: breadth))
        subviews.dropFirst(2).first?.place(at: start, anchor: anchor, proposal: edge.proposal(length: depth, breadth: breadth))
    }

    private func room(_ proposal: ProposedViewSize, content: LayoutSubview?) -> (limit: CGFloat, breadth: CGFloat, content: CGFloat?) {
        let (width, height) = (proposal.width.flatMap(\.nonnegativeFinite), proposal.height.flatMap(\.nonnegativeFinite))
        let ideal = width == nil || height == nil || crossExtent == .content ? content?.sizeThatFits(.unspecified) ?? .zero : .zero
        let available = CGSize(width: width ?? ideal.width.nonnegativeFinite ?? 0, height: height ?? ideal.height.nonnegativeFinite ?? 0)
        let (limit, cross) = edge.oriented(available.width, available.height)
        let idealCross = edge.oriented(ideal.width, ideal.height).1
        let breadth = crossExtent.resolve(in: cross, content: idealCross) ?? cross
        let fitted = stops.measuresContent ? content?.sizeThatFits(edge.proposal(length: nil, breadth: breadth)) : nil
        return (limit, breadth, fitted.map { edge.oriented($0.width, $0.height).0 })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Edge {
    fileprivate func proposal(length: CGFloat?, breadth: CGFloat?) -> ProposedViewSize {
        let (width, height) = oriented(length, breadth)
        return ProposedViewSize(width: width, height: height)
    }
}
