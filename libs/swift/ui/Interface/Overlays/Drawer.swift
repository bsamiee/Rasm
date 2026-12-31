internal import Algorithms
internal import AppKit
private import CasePathsCore
internal import Desktop
public import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Drawer<Content: View>: View {
    private enum InputSource: Equatable {
        case grip
        case scrollContent
    }

    private enum Interaction: Equatable {
        case idle
        case interrupted(InputSource)
        case pointer(source: InputSource, offset: CGFloat)
        case wheel(source: InputSource, sequence: WheelSequence<CGFloat>)
        case dismissing(extent: CGFloat, velocity: Double)

        var isTracking: Bool {
            switch self {
            case .pointer, .wheel: true
            case .idle, .interrupted, .dismissing: false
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

    private struct AxisProjection: Equatable {
        let isVertical: Bool
        let normal: CGVector

        init(edge: Edge, direction: LayoutDirection) { (isVertical, normal) = (!edge.isHorizontal, edge.physical(in: direction).outwardNormal) }

        var wheelAxis: Axis { isVertical ? .vertical : .horizontal }
        var dragAxis: Drag.AxisLock { isVertical ? .vertical : .horizontal }
        var sign: CGFloat { normal.dx + normal.dy }

        func outward(_ travel: CGVector) -> CGFloat { travel.dx * normal.dx + travel.dy * normal.dy }
    }

    private struct Controls {
        let axis: AxisProjection
        let stops: DrawerStops
        let canResize: Bool
        let canDismiss: Bool

        var isInteractive: Bool { canResize || canDismiss }
    }

    private struct PullContext: Equatable {
        let axis: AxisProjection?
        let owner: Overlay.Presentation?
        let selection: Extent
        let stop: DrawerStops.Stop
        let allowsScrollHandoff: Bool
    }

    @Environment(\.overlayPresentation) private var presentation
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.theme) private var theme

    @State private var measured = CGSize.zero
    @State private var interaction = Interaction.idle
    @State private var scrollHandoff = DrawerScrollHandoff()

    @FocusState private var isGripFocused: Bool

    @Binding private var selection: Extent

    private let edge: Edge
    private let detents: [Extent]
    private let crossExtent: Extent
    private let preferredGripDepth: CGFloat?
    private let gripLabel: Text
    private let allowsScrollHandoff: Bool
    private let surface: SurfaceStyle.Tier?
    private let gripColor: AdaptiveColor?
    private let onDimmingChange: (@MainActor (Double) -> Void)?
    private let content: Content

    public init(
        detents: [Extent], selection: Binding<Extent>, gripLabel: Text, edge: Edge = .bottom, crossExtent: Extent = .fraction(1), gripDepth: CGFloat? = nil, allowsScrollHandoff: Bool = true,
        surface: SurfaceStyle.Tier? = .panel, gripColor: AdaptiveColor? = nil, onDimmingChange: (@MainActor (Double) -> Void)? = nil, @ContentBuilder content: () -> Content
    ) {
        self.edge = edge
        self.detents = detents
        _selection = selection
        self.gripLabel = gripLabel
        self.crossExtent = crossExtent
        self.preferredGripDepth = gripDepth
        self.allowsScrollHandoff = allowsScrollHandoff
        self.surface = surface
        self.gripColor = gripColor
        self.onDimmingChange = onDimmingChange
        self.content = content()
    }

    public var body: some View {
        let axis = AxisProjection(edge: edge, direction: direction)
        let allowsDismissal = presentation?.overlay.allowsInteractiveDismissal == true
        let (limit, contentLength) = edge.oriented(measured.width, measured.height)
        let stops = DrawerStops(
            detents, selection: selection, limit: limit, content: contentLength.positiveFinite, allowsDismissal: allowsDismissal, gripDepth: preferredGripDepth ?? theme.panels.drawerGripDepth)
        let acceptsInput =
            switch presentation?.phase {
            case nil, .presenting, .presented: isEnabled
            case .queued, .confirmingClose, .dismissing, .finished: false
            }
        let controls = Controls(axis: axis, stops: stops, canResize: acceptsInput && stops.canResize, canDismiss: acceptsInput && allowsDismissal && stops.limit > 0)
        let isDeparting = presentation?.phase.is(\.dismissing) == true
        let extent = interaction.extent(in: stops, canDismiss: controls.canDismiss, hasBegunDeparture: isDeparting)
        let vertical = axis.isVertical
        let context = PullContext(axis: controls.isInteractive ? axis : nil, owner: presentation, selection: selection, stop: stops.selected, allowsScrollHandoff: allowsScrollHandoff)

        DrawerLayout(edge: edge, crossExtent: crossExtent, stops: stops, extent: extent) {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true).onGeometryChange(for: CGSize.self, of: \.size) { size in measured = size }
            bodyContainer(controls).accessibilityHidden(extent <= stops.gripDepth)
            gripperView(controls).accessibilityHidden(extent == 0 || !controls.isInteractive)
        }.surface(surface, in: theme.surfaceShape(.panel)).onGeometryChange(for: Double.self) { proxy in
            stops.dimmingProgress(for: vertical ? proxy.size.height : proxy.size.width)
        } action: { progress in
            presentation?.backdropOpacity = progress
            onDimmingChange?(progress)
        }.onChange(of: context) { prior, current in
            let moved = prior.owner !== current.owner
            (moved ? prior.owner : nil)?.backdropOpacity = 1
            (moved ? current.owner : nil)?.backdropOpacity = stops.dimmingProgress(for: stops.selected.extent)
            let changed = moved || prior.axis != current.axis || prior.selection != current.selection || prior.stop != current.stop
            interaction =
                switch interaction {
                case .pointer(let source, _) where changed || source == .scrollContent && !current.allowsScrollHandoff: .interrupted(source)
                case .wheel(let source, _) where changed || source == .scrollContent && !current.allowsScrollHandoff: .idle
                case .dismissing where moved: .idle
                default: interaction
                }
        }.onChange(of: presentation?.phase) { previous, current in interaction = previous?.confirmingClose != nil && current?.isLive == true && !interaction.isTracking ? .idle : interaction }
            .onDisappear {
                interaction = .idle
                (presentation?.phase.isLive == true ? presentation : nil)?.backdropOpacity = 1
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

    private func bodyContainer(_ controls: Controls) -> some View {
        SettledLayout(edge: edge, stops: controls.stops, pixelLength: pixelLength) { VStack(spacing: 0) { content }.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity) }
            .clipped().contentShape(.interaction, .rect).onScrollGeometryChange(
                for: DrawerScrollHandoff.self, of: { DrawerScrollHandoff($0, edge: edge, layoutDirection: direction, tolerance: pixelLength) }, action: { _, boundary in scrollHandoff = boundary }
            ).onRoutedWheel { wheel($0, source: .scrollContent, controls: controls) }.pointerDrag(
                Drag.Configuration(minimumDistance: theme.panels.drawerScrollHandoffDistance, axisLock: controls.axis.dragAxis, isCancellableByScrollGesture: false),
                isEnabled: allowsScrollHandoff && controls.isInteractive, shouldBegin: { _ in scrollHandoff.isAtScrollBoundary }, onTransition: { drag($0, source: .scrollContent, controls: controls) }
            )
    }

    private func gripperView(_ controls: Controls) -> some View {
        let vertical = controls.axis.isVertical
        let grip = theme.panels.drawerGripSize
        return Color.clear.overlay {
            theme.surfaceShape(.pill).fill(gripColor ?? theme.colors.secondary).frame(maxWidth: vertical ? grip.width : grip.height, maxHeight: vertical ? grip.height : grip.width).allowsHitTesting(
                false)
        }.contentShape(.interaction, .rect).pointerStyle(controls.canResize ? (vertical ? .rowResize : .columnResize) : nil).focusable(
            controls.isInteractive, interactions: controls.canResize ? .edit : .activate
        ).focused($isGripFocused).focusEffectDisabled().focusVisibleRing(isFocused: isGripFocused, tier: .pill).onKeyPress(
            keys: KeyEquivalent.arrows.union([.home, .end, .return, .space]), phases: [.down, .repeat]
        ) { press in handleGripKey(press, controls: controls) }.onRoutedWheel { wheel($0, source: .grip, controls: controls) }.pointerDrag(
            Drag.Configuration(axisLock: controls.axis.dragAxis), isEnabled: controls.isInteractive
        ) { transition in drag(transition, source: .grip, controls: controls) }.layoutDirectionBehavior(.fixed).allowsHitTesting(controls.isInteractive).accessibilityRepresentation {
            let dismiss = (controls.canDismiss ? presentation : nil).map { context in
                Button {
                    context.dismiss(.gesture)
                } label: {
                    Text(.dismiss)
                }
            }
            let stops = controls.stops
            switch (controls.canResize, controls.canDismiss) {
            case (true, _):
                gripLabel.accessibilityValue(Text(Double(stops.limit > 0 ? stops.selected.extent / stops.limit : 0), format: .percent.precision(.fractionLength(0)))).accessibilityAdjustableAction {
                    change in
                    let constraint: (CGFloat) -> Bool =
                        switch change {
                        case .increment: { $0 > stops.selected.extent }
                        case .decrement: { $0 < stops.selected.extent }
                        @unknown default: { _ in false }
                        }
                    selection = stops.nearest(to: stops.selected.extent, where: constraint) ?? selection
                }.accessibilityActions { dismiss }
            case (false, true): dismiss.accessibilityLabel(gripLabel)
            case (false, false): EmptyView()
            }
        }
    }

    // --- [INPUT]

    private func handleGripKey(_ press: KeyPress, controls: Controls) -> KeyPress.Result {
        let stops = controls.stops
        let selected = stops.selected.extent
        let pointed = press.key.edge(in: .leftToRight)?.outwardNormal
        let target: Extent? =
            switch (controls.canResize && press.modifiers.isDisjoint(with: [.command, .control, .option]), press.key, pointed.map(controls.axis.outward)) {
            case (false, _, _): nil
            case (true, .home, _): stops.nearest(to: stops.minimum)
            case (true, .end, _): stops.nearest(to: stops.maximum)
            case (true, _, let outward?) where outward != 0: stops.nearest(to: selected) { extent in outward < 0 ? extent > selected : extent < selected }
            case (true, _, _): nil
            }
        switch target {
        case nil where !controls.canResize && controls.canDismiss && press.phase == .down && press.modifiers.isEmpty && (press.key == .space || press.key == .return):
            presentation?.dismiss(.gesture)
            return .handled
        case let target?:
            selection = target
            return .handled
        case nil: return .ignored
        }
    }

    private func wheel(_ delivery: WheelDelivery, source: InputSource, controls: Controls) -> Bool {
        switch delivery {
        case .packet(let packet, _, _, let onset) where controls.isInteractive && (source == .grip || allowsScrollHandoff):
            let sample = WheelSample(packet, axis: controls.axis.wheelAxis, startsSequence: onset != nil)
            let sequence: WheelSequence<CGFloat>? =
                switch interaction {
                case .wheel(let owner, let active) where owner == source: active
                case .idle where onset != nil && !sample.isMomentum && (source == .grip || scrollHandoff.canBeginDrawerDrag(outwardDelta: sample.delta * controls.axis.sign)): .idle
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
            default: ()
            }
            return false
        }
    }

    private func drag(_ transition: Drag.Transition, source: InputSource, controls: Controls) {
        let translation = transition.sample?.translation ?? .zero
        let offset = controls.axis.outward(CGVector(dx: translation.width, dy: translation.height))
        let accepts: Bool =
            switch interaction {
            case .idle: source == .grip || scrollHandoff.canBeginDrawerDrag(outwardDelta: offset)
            case .pointer(let owner, _): source == owner
            case .interrupted, .wheel, .dismissing: false
            }
        let admitted = accepts && controls.isInteractive && (source == .grip || allowsScrollHandoff)
        switch (transition.phase, interaction) {
        case (.active, _) where admitted: interaction = .pointer(source: source, offset: offset)
        case (.active, .idle): interaction = .interrupted(source)
        case (.ended, _) where admitted: finishGesture(offset: offset, velocity: transition.sample.map { controls.axis.outward($0.velocity) } ?? 0, controls: controls)
        case (.ended, .interrupted(source)), (.cancelled, .interrupted(source)), (.cancelled, .pointer(source, _)), (.ended, .pointer(source, _)): interaction = .idle
        default: ()
        }
    }

    private func finishGesture(offset: CGFloat, velocity: CGFloat, controls: Controls) {
        switch controls.stops.resolveDragEnd(
            outwardOffset: offset, outwardVelocity: velocity, canDismiss: controls.canDismiss, canResize: controls.canResize, dismissVelocity: theme.panels.drawerDismissVelocity,
            dismissDistance: presentation?.overlay.swipe?.distance ?? theme.panels.drawerDismissDistance)
        {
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
    }

    private func springAnimation(initialVelocity: Double = 0) -> Animation { .interpolatingSpring(theme.motion.snappy, initialVelocity: initialVelocity) }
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
    let content: CGFloat?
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

    init(_ detents: [Extent], selection: Extent, limit: CGFloat, content: CGFloat? = nil, allowsDismissal: Bool, gripDepth: CGFloat = PanelMetrics().drawerGripDepth) {
        let safeLimit = limit.positiveFinite ?? 0
        self.detents = detents
        self.selection = selection
        self.preferredGripDepth = gripDepth.nonnegativeFinite ?? PanelMetrics().drawerGripDepth
        self.allowsDismissal = allowsDismissal
        self.limit = safeLimit
        self.content = content

        let preferredDepth = min(preferredGripDepth, safeLimit * 0.5)
        let insetStops = Self.resolvedStops(detents, in: safeLimit - preferredDepth, content: content).map { stop in Stop(detent: stop.detent, extent: stop.extent + preferredDepth) }
        let grip: (depth: CGFloat, stops: [Stop])
        switch insetStops.minAndMax(by: { lhs, rhs in lhs.extent < rhs.extent }) {
        case let bounds? where bounds.min.extent < bounds.max.extent: grip = (preferredDepth, insetStops)
        default:
            let full = Self.resolvedStops(detents, in: safeLimit, content: content.map { $0 + preferredDepth })
            grip =
                switch full.minAndMax(by: { lhs, rhs in lhs.extent < rhs.extent }) {
                case let bounds? where bounds.min.extent < bounds.max.extent: (min(preferredDepth, bounds.min.extent * 0.5), full)
                case _ where allowsDismissal: (preferredDepth, insetStops)
                default: (0, Self.resolvedStops(detents, in: safeLimit, content: content))
                }
        }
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
        limit == self.limit ? self : Self(detents, selection: selection, limit: limit, content: content, allowsDismissal: allowsDismissal, gripDepth: preferredGripDepth)
    }

    func settledExtent(covering extent: CGFloat, tolerance: CGFloat = 0.5) -> CGFloat { resolvedStops.lazy.map(\.extent).filter { stop in stop + tolerance >= extent }.min() ?? maximum }

    func visibleExtent(outwardOffset: CGFloat, canDismiss: Bool, rubberBand: RubberBand = .standard) -> CGFloat {
        let proposed = selected.extent - (outwardOffset.isFinite ? outwardOffset : 0)
        let dimension = Double(max(1, limit))
        return switch (proposed > maximum, !canDismiss && proposed < minimum) {
        case (true, _): maximum + CGFloat(rubberBand.offset(for: Double(proposed - maximum), dimension: dimension))
        case (false, true): max(0, minimum - CGFloat(rubberBand.offset(for: Double(minimum - proposed), dimension: dimension)))
        case (false, false): max(0, proposed)
        }
    }

    func dimmingProgress(for extent: CGFloat) -> Double { maximum > 0 && extent.isFinite ? min(max(Double(extent / maximum), 0), 1) : 0 }

    func nearest(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> Extent? { nearestStop(to: target, where: includes)?.detent }

    func resolveDragEnd(
        outwardOffset: CGFloat, outwardVelocity: CGFloat, canDismiss: Bool, canResize: Bool, dismissVelocity: CGFloat = PanelMetrics().drawerDismissVelocity,
        dismissDistance: CGFloat = PanelMetrics().drawerDismissDistance
    ) -> DrawerDragResolution {
        let current = visibleExtent(outwardOffset: outwardOffset, canDismiss: canDismiss)
        let velocity = outwardVelocity.isFinite ? outwardVelocity : 0
        let projected = current - CGFloat(QuarticMomentum(initialVelocity: Double(velocity)).totalOffset)
        let threshold = minimum - min(dismissDistance, minimum * 0.5)
        let crossesThreshold = current < minimum && min(current, projected) <= threshold
        let flicksPastMinimum = velocity >= dismissVelocity && current <= minimum + dismissDistance

        return switch (canDismiss && (crossesThreshold || flicksPastMinimum), canResize) {
        case (true, _): .dismiss(departureExtent: current, velocity: Motion.relativeVelocity(gestureVelocity: Double(-velocity), from: Double(current), to: 0))
        case (false, true):
            nearestStop(to: projected).map { target in
                .snap(detent: target.detent, velocity: Motion.relativeVelocity(gestureVelocity: Double(-velocity), from: Double(current), to: Double(target.extent)))
            } ?? .snap(detent: selected.detent, velocity: 0)
        case (false, false): .snap(detent: selected.detent, velocity: 0)
        }
    }

    private func nearestStop(to target: CGFloat, where includes: (CGFloat) -> Bool = { _ in true }) -> Stop? {
        let candidate = resolvedStops.filter { stop in includes(stop.extent) }.min { lhs, rhs in (abs(lhs.extent - target), lhs.extent) < (abs(rhs.extent - target), rhs.extent) }
        return candidate.map { stop in includes(selected.extent) && abs(selected.extent - target) <= abs(stop.extent - target) ? selected : stop }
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

    func evaluateWheel(sample: WheelSample, sequence: WheelSequence<CGFloat>, outwardOffset: CGFloat, sign: CGFloat) -> (sequence: WheelSequence<CGFloat>, step: WheelStep, consumed: Bool)? {
        let delta = sample.delta * sign
        let next = sequence.declines(sample) ? nil : sequence.receiving(sample, position: outwardOffset, advance: { (sample.startsSequence ? 0 : $0) + delta }, finalize: { $0 })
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

private struct SettledLayout: Layout {
    let edge: Edge
    let stops: DrawerStops
    let pixelLength: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let ideal = proposal.width == nil || proposal.height == nil ? subviews.first?.sizeThatFits(proposal) ?? .zero : .zero
        return CGSize(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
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
        let (limit, cross, idealCross) = edge.isHorizontal ? (available.width, available.height, ideal.height) : (available.height, available.width, ideal.width)
        let breadth = crossExtent.resolve(in: cross, content: idealCross) ?? cross
        let fitted = stops.measuresContent ? content?.sizeThatFits(edge.proposal(length: nil, breadth: breadth)) : nil
        return (limit, breadth, fitted.map { edge.isHorizontal ? $0.width : $0.height })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { fileprivate func point(at unit: UnitPoint) -> CGPoint { CGPoint(x: minX + width * unit.x, y: minY + height * unit.y) } }

extension Edge {
    fileprivate func proposal(length: CGFloat?, breadth: CGFloat?) -> ProposedViewSize {
        let (width, height) = oriented(length, breadth)
        return ProposedViewSize(width: width, height: height)
    }
}
