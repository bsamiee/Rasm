public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RadialMenuItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public var icon: SymbolSource? = nil
    public var role: ButtonRole? = nil
    public var isEnabled: Bool = true
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RadialMenuAppearance: Hashable, Sendable {
    public static let standard = Self()

    public var highlightScale: CGFloat = 1.08
    public var minimumHubDiameter: CGFloat?
    public var hubRadiusMultiplier: Double = 1.45
    public var slotRingFraction: Double = 0.52
    public var surface: SurfaceStyle.Tier? = .panel
    public var itemCorners: CornerRadii.Tier = .pill
    public var hubCorners: CornerRadii.Tier = .pill
    public var hubSurface: SurfaceStyle.Tier? = .opaque()
    public var hubSymbol: String? = "circle.circle"
    public var pointsPerStep: CGFloat?
    public var acceptsOnClick: Bool = false
}

public struct RadialMenu<ID: Hashable & Sendable>: View {
    @MainActor public final class Invocation {
        public enum Settlement: Equatable, Sendable {
            case accepted
            case cancelled
            case alreadyEnded
        }

        @MainActor fileprivate struct Placement {
            let target: AnyHashable
            let value: EditSession<Double>
            let axis: AdjustableAxis

            func matches(_ hold: EditSession<Double>) -> Bool { hold.isCurrent(for: value) && hold.isUndisturbed && Edit.matches(hold.value, value.value) }

            func change(_ next: (Double, NumericScale) -> Double?) -> (from: Double, to: Double)? {
                let from = value.value
                let scale = axis.admitted
                let proposed = scale.isEmpty ? nil : next(from, scale)
                return proposed.flatMap { value in
                    let to = scale.snap(value, bypassingAttraction: true)
                    return value.isFinite && !Edit.matches(from, to) ? (from, to) : nil
                }
            }
        }

        private enum Phase {
            case open
            case adjusting
            case ended
        }

        private enum Adjustment {
            case changed
            case unchanged
            case invalidated
        }

        private let resolve: @MainActor (ID) -> Placement?
        private var phase = Phase.open
        private var targets: [ID: AnyHashable] = [:]
        private var holds: OrderedDictionary<AnyHashable, EditSession<Double>> = [:]

        public init<Target: Hashable>(adjustment: @escaping @MainActor (ID) -> (target: Target, value: EditSession<Double>, axis: AdjustableAxis)?) {
            resolve = { id in adjustment(id).map { Placement(target: AnyHashable($0.target), value: $0.value, axis: $0.axis) } }
        }

        isolated deinit { end(reverting: true) }

        @discardableResult public func end(reverting: Bool) -> Settlement {
            switch exchange(&phase, with: .ended) {
            case .ended: return .alreadyEnded
            case .adjusting: return .cancelled
            case .open: return finish(reverting: reverting)
            }
        }

        @discardableResult public func adjust(_ id: ID, onCancel: @MainActor () -> Void = {}, to next: (Double, NumericScale) -> Double?) -> Bool {
            switch phase {
            case .adjusting, .ended: return false
            case .open:
                phase = .adjusting
                let adjustment = apply(id, to: next)
                switch (phase, adjustment) {
                case (.ended, _):
                    finish(reverting: true)
                    return false
                case (_, .invalidated):
                    phase = .ended
                    finish(reverting: true)
                    onCancel()
                    return false
                case (_, .changed), (_, .unchanged):
                    phase = .open
                    return adjustment == .changed
                }
            }
        }

        fileprivate var hasEnded: Bool { phase == .ended }

        fileprivate func placement(of id: ID) -> Placement? { hasEnded ? nil : resolve(id) }

        fileprivate func canAdjust(_ id: ID) -> Bool { targets[id] != nil || placement(of: id) != nil }

        fileprivate func holdsUnavailable(in enabled: [ID]) -> Bool { targets.keys.contains { !enabled.contains($0) } }

        private func current(_ id: ID, target: AnyHashable) -> Placement? {
            switch (holds[target], resolve(id)) {
            case (let hold?, let placed?) where placed.target == target && placed.matches(hold): placed
            default: nil
            }
        }

        private func apply(_ id: ID, to next: (Double, NumericScale) -> Double?) -> Adjustment {
            switch (targets[id], placement(of: id)) {
            case (nil, nil): return .unchanged
            case (_?, nil): return .invalidated
            case (let target?, let placed?) where placed.target != target: return .invalidated
            case (_, let placed?):
                let held = holds[placed.target]
                let eligible = held.map(placed.matches) != false && !hasEnded
                switch (eligible ? placed.change(next) : nil, phase) {
                case (nil, _): return eligible ? .unchanged : .invalidated
                case (let change?, .adjusting): return write(change, for: id, at: placed, using: held ?? placed.value.claim())
                default: return .invalidated
                }
            }
        }

        private func write(_ change: (from: Double, to: Double), for id: ID, at placed: Placement, using hold: EditSession<Double>?) -> Adjustment {
            let target = placed.target
            holds[target] = hold
            targets[id] = target
            switch (hold, hasEnded ? nil : current(id, target: target)) {
            case (let hold?, let fresh?) where fresh.axis.admitted == placed.axis.admitted && Edit.matches(hold.value, change.from) && !hasEnded:
                hold.set(change.to)
                return !hasEnded && current(id, target: target) != nil && !Edit.matches(hold.value, change.from) ? .changed : .invalidated
            default: return .invalidated
            }
        }

        @discardableResult private func finish(reverting: Bool) -> Settlement {
            let accept = !reverting && targets.allSatisfy { id, target in current(id, target: target) != nil }
            targets.removeAll()
            return exchange(&holds, with: [:]).values.reduce(accept ? .accepted : .cancelled) { result, hold in hold.end(reverting: result != .accepted) ? .accepted : .cancelled }
        }
    }

    private struct Targets: Equatable {
        let invocation: ObjectIdentifier?
        let slots: [ID?]
        let center: ID?
        let enabledSlots: [Int]
        let centerEnabled: Bool
        let isEnabled: Bool
        let rings: Int
        let metrics: RadialMetrics
        let direction: LayoutDirection
        let appearance: RadialMenuAppearance
        let outline: Path
    }

    private enum Tracking {
        case choosing(RadialState, over: Targets)
        case adjusting(ID, fraction: Double, over: Targets)
        case invalidated

        var state: RadialState? {
            switch self {
            case .choosing(let state, _): state
            case .adjusting, .invalidated: nil
            }
        }

        func retargeted(to current: Targets) -> Self {
            switch self {
            case .choosing(_, let targets) where targets != current, .adjusting(_, _, let targets) where targets != current: .invalidated
            case .choosing, .adjusting, .invalidated: self
            }
        }
    }

    private let items: [RadialMenuItem<ID>?]
    private let enabledSlots: [Int]
    private let enabledIDs: [ID]
    private let selection: Binding<ID?>?
    private let invocation: Invocation?
    private let centerItem: RadialMenuItem<ID>?
    private let ringCount: Int
    private let metrics: RadialMetrics
    private let outline: DirectionalShape
    private let onSelect: @MainActor (RadialMenuItem<ID>, Int) -> Void
    private let onCancel: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.radialMenuAppearance) private var appearance
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale

    @State private var drag: Tracking?
    @State private var chosen: ID?
    @State private var chosenRing = 0
    @State private var wheel: (id: ID, steps: PixelStepAccumulator)?

    @FocusState private var isFocused: Bool

    @AccessibilityFocusState private var spoken: ID?

    public init(
        items: [RadialMenuItem<ID>?], selection: Binding<ID?>? = nil, invocation: Invocation? = nil, center: RadialMenuItem<ID>? = nil, ringCount: Int = 1, metrics: RadialMetrics = .standard,
        outline: some Shape = Circle(), onSelect: @escaping @MainActor (RadialMenuItem<ID>, Int) -> Void, onCancel: @escaping @MainActor () -> Void = {}
    ) {
        self.items = items
        enabledSlots = items.indices.filter { items[$0]?.isEnabled == true }
        enabledIDs = enabledSlots.compactMap { items[$0]?.id }
        self.selection = selection
        self.invocation = invocation
        centerItem = center
        self.ringCount = max(1, ringCount)
        self.metrics = metrics
        self.outline = DirectionalShape(outline)
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    private var highlighted: Binding<ID?> { selection ?? $chosen }
    private var origin: CGPoint { CGPoint(x: metrics.outerRadius, y: metrics.outerRadius) }
    private var enabledCenter: RadialMenuItem<ID>? { centerItem.flatMap { $0.isEnabled ? $0 : nil } }

    private var slot: Int? {
        switch drag {
        case .choosing(let state, _)?: state.currentSlot
        case .invalidated?: nil
        case .adjusting?, nil: highlighted.wrappedValue.flatMap { id in items.firstIndex { $0?.id == id } }
        }
    }

    private var ring: Int { min(max(0, drag?.state?.ringIndex ?? chosenRing), ringCount - 1) }
    private var resting: RadialState { RadialState(origin: origin, slotCount: items.count, currentSlot: slot, ringIndex: ring) }

    private func item(at slot: Int?) -> RadialMenuItem<ID>? {
        let item = slot.map { slot in items.indices.contains(slot) ? items[slot] : nil } ?? centerItem
        return item.flatMap { isEnabled && $0.isEnabled ? $0 : nil }
    }

    // --- [PRESENTATION]

    public var body: some View {
        let activeSlot = slot.flatMap { index in item(at: index).map { _ in index } }
        let focused = slots(activeSlot: activeSlot).focusable(isEnabled, interactions: .edit).focused($isFocused).defaultFocus($isFocused, true).focusEffectDisabled()
        let moves: ((MoveCommandDirection) -> Void)? = drag == nil ? { direction in step(direction) } : nil
        let steered = focused.onMoveCommand(perform: moves).onFieldKey([.pageUp, .pageDown]) { press in isEnabled && press.heldModifiers.isEmpty && stepRing(press.key == .pageUp ? 1 : -1) }
        let keyed = steered.onFieldKey([.return, .space, .escape], phases: .down) { press in
            isEnabled && press.heldModifiers.isEmpty && (press.key == .escape ? dismiss() : drag == nil && settle(.select(item(at: slot), ring)))
        }
        let routed = keyed.onRoutedWheel { delivery in scroll(delivery, over: activeSlot) }.escapeAction(isFocused && isEnabled ? dismiss : nil)
        let opening = invocation.map(ObjectIdentifier.init)
        return routed.onChange(of: spoken) { _, id in highlightSpoken(id) }.onChange(of: enabledIDs) { previous, current in keepHighlight(in: current, after: previous) }.accessibilityElement(
            children: .contain
        ).onDisappear { invocation?.end(reverting: true) }.id(opening).onChange(of: opening) { (drag, chosen, chosenRing, wheel, spoken) = (nil, nil, 0, nil, nil) }
    }

    private func highlightSpoken(_ id: ID?) {
        let isCenter = id != nil && id == centerItem?.id
        let reached = id.flatMap { id in enabledIDs.contains(id) ? id : nil } ?? highlighted.wrappedValue
        highlighted.commit(isCenter ? nil : reached)
        chosenRing = isCenter ? 0 : chosenRing
    }

    private func keepHighlight(in current: [ID], after previous: [ID]) {
        let kept = highlighted.wrappedValue.flatMap { id in RovingFocus.reconcile(in: current, current: id, previousOrder: previous) }
        move(to: kept, ring: chosenRing)
    }

    private func slots(activeSlot: Int?) -> some View {
        let diameter = metrics.outerRadius * 2
        let frame = CGRect(origin: .zero, size: CGSize(width: diameter, height: diameter))
        let positioned = items.enumerated().compactMap { index, item in item.map { (slot: index, item: $0) } }
        let radius = (metrics.innerRadius + metrics.outerRadius) * (appearance.slotRingFraction.positiveFinite ?? RadialMenuAppearance.standard.slotRingFraction)
        let displayed = outline.path(in: frame).applying(outline.layoutDirectionBehavior.transform(in: frame, for: layoutDirection))
        let targets = Targets(
            invocation: invocation.map(ObjectIdentifier.init), slots: items.map { $0?.id }, center: centerItem?.id, enabledSlots: enabledSlots, centerEnabled: enabledCenter != nil,
            isEnabled: isEnabled, rings: ringCount, metrics: metrics, direction: layoutDirection, appearance: appearance, outline: displayed)
        let backdrop = outline.fill(.clear).surface(appearance.surface, in: outline).contentShape(outline).pointerDrag(
            Drag.Configuration(minimumDistance: 0), isEnabled: isEnabled && (targets.centerEnabled || !targets.enabledSlots.isEmpty), shouldBegin: { contact in displayed.contains(contact.start) }
        ) { transition in receive(transition, over: targets) }.onChange(of: targets) { _, targets in
            wheel = nil
            drag = drag?.retargeted(to: targets)
            switch drag {
            case .invalidated? where invocation != nil: settle(.cancel)
            case _ where invocation?.holdsUnavailable(in: isEnabled ? enabledIDs : []) == true: settle(.cancel)
            default: ()
            }
        }
        return ZStack {
            backdrop
            RadialLayout(radius: radius, metrics: metrics) {
                ForEach(positioned, id: \.item.id) { index, item in
                    button(item, slot: index, ring: ring, isHighlighted: activeSlot == index).layoutValue(key: RadialLayout.Slot.self, value: (index, items.count))
                }
            }
            centerHub(activeSlot.flatMap { items[$0] })
        }.frame(width: diameter, height: diameter).contentShape(outline)
    }

    @ContentBuilder private func button(_ item: RadialMenuItem<ID>, slot: Int?, ring: Int, isHighlighted: Bool) -> some View {
        let activeFill = item.role == .destructive ? theme.colors.destructive : theme.colors.accent
        let ink = isEnabled && item.isEnabled ? theme.colors.primary : theme.colors.disabled
        let foreground = isHighlighted ? SwiftUI.Color(theme.colors.foreground(ink, on: activeFill)) : ink.swiftUIColor
        let placed = slot.flatMap { _ in invocation?.placement(of: item.id) }
        let shape = theme.surfaceShape(appearance.itemCorners)
        let position = ringCount > 1 && slot != nil ? Text("Ring \(ring + 1) of \(ringCount)", bundle: .module) : Text(verbatim: "")
        let control = Button(role: item.role) {
            settle(.select(self.item(at: slot), slot == nil ? 0 : ring))
        } label: {
            VStack(spacing: theme.spacing.xxs) {
                item.icon.map { Glyph($0).font(theme.typography.headline) }
                Text(item.title).font(theme.typography.caption).lineLimit(1)
            }.foregroundStyle(foreground).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(isHighlighted ? activeFill.swiftUIColor : .clear, in: shape)
                .contentShape(.interaction, shape)
        }.buttonStyle(.plain).disabled(!item.isEnabled).focusable(false).accessibilityFocused($spoken, equals: item.id).focusVisibleRing(isFocused: isFocused && isHighlighted, in: shape)
            .accessibilityAddTraits(isHighlighted ? .isSelected : []).accessibilityValue(placed.map { $0.axis.describe($0.value.value, locale) } ?? position).scaleEffect(
                isHighlighted && motionPolicy.permitsMotion ? appearance.highlightScale.positiveFinite ?? RadialMenuAppearance.standard.highlightScale : 1
            ).motionAnimation(.micro, value: isHighlighted)
        switch placed {
        case .some: control.accessibilityAdjustableAction { direction in advance(item.id, by: direction == .increment ? 1 : -1) }
        case nil: control
        }
    }

    private func centerHub(_ highlighted: RadialMenuItem<ID>?) -> some View {
        let multiplier = appearance.hubRadiusMultiplier.positiveFinite ?? RadialMenuAppearance.standard.hubRadiusMultiplier
        let hub = max(appearance.minimumHubDiameter?.nonnegativeFinite ?? theme.spacing.xl, metrics.innerRadius * multiplier)
        return ZStack {
            SwiftUI.Color.clear.surface(appearance.hubSurface, in: theme.surfaceShape(appearance.hubCorners)).allowsHitTesting(false)

            switch (centerItem, highlighted) {
            case (let center?, _): button(center, slot: nil, ring: 0, isHighlighted: isFocused && center.isEnabled && drag == nil && slot == nil).id(center.id)
            case (nil, let item?):
                VStack(spacing: 0) {
                    Text(item.title).font(theme.typography.caption2).foregroundStyle(theme.colors.primary).lineLimit(1)
                    (ringCount > 1 ? Text("Ring \(ring + 1)", bundle: .module) : nil).map { badge in badge.font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).monospacedDigit() }
                }.padding(.horizontal, theme.spacing.xxs).allowsHitTesting(false).accessibilityHidden(true)
            case (nil, nil):
                appearance.hubSymbol.map { SystemSymbol($0).resolved.image.font(theme.typography.caption).foregroundStyle(theme.colors.muted).allowsHitTesting(false).accessibilityHidden(true) }
            }
        }.frame(width: hub, height: hub)
    }

    // --- [KEYS]

    private func step(_ direction: MoveCommandDirection) {
        let heading = direction.edge(in: layoutDirection).map { RadialState.degrees(of: $0.outwardNormal) }
        move(to: heading.map { resting.stepping(toward: $0, hasCenter: enabledCenter != nil, eligibleSlots: enabledSlots, metrics: metrics) } ?? resting)
    }

    private func stepRing(_ delta: Int) -> Bool {
        let state = resting
        let next = drag == nil && ringCount > 1 ? state.stepping(ringDelta: delta, maxRings: ringCount, eligibleSlots: enabledSlots, metrics: metrics) : state
        switch (next.ringIndex, next.currentSlot) {
        case (state.ringIndex, state.currentSlot): return false
        default:
            move(to: next)
            return true
        }
    }

    private func move(to next: RadialState) { move(to: next.currentSlot.flatMap { items[$0]?.id }, ring: next.ringIndex) }

    private func move(to id: ID?, ring: Int) {
        highlighted.commit(id)
        chosenRing = ring
        spoken = spoken.flatMap { _ in id ?? enabledCenter?.id }
    }

    // --- [ADJUSTMENTS]

    @discardableResult private func advance(_ id: ID, by steps: Double) -> Bool {
        isEnabled && enabledIDs.contains(id) && invocation?.adjust(id, onCancel: cancelled) { value, scale in scale.neighbor(of: value, by: steps) } == true
    }

    private func scroll(_ delivery: WheelDelivery, over slot: Int?) -> Bool {
        switch (delivery, slot.flatMap { items[$0]?.id }) {
        case (.packet(let event, _, _, let onset), let id?) where drag == nil && isEnabled && invocation?.canAdjust(id) == true:
            let horizontal = layoutDirection == .rightToLeft ? -event.delta.dx : event.delta.dx
            let dominant = abs(horizontal) >= abs(event.delta.dy) ? horizontal : event.delta.dy
            switch event.timing.stage {
            case .impulse:
                wheel = nil
                return event.hasMotion && advance(id, by: dominant.sign == .minus ? -1 : 1)
            case .gesture(.began), .gesture(.changed), .gesture(.ended):
                let size = event.unit == .points ? appearance.pointsPerStep?.positiveFinite : nil
                let resumes = onset == nil && !event.timing.startsSequence && wheel?.id == id && wheel?.steps.stepSize == size
                wheel = resumes ? wheel : size.flatMap(PixelStepAccumulator.init(stepSize:)).map { (id, $0) }
                let steps = wheel?.steps.accumulate(dominant) ?? (event.hasMotion ? dominant.sign == .minus ? -1 : 1 : 0)
                let consumed = steps == 0 ? wheel != nil : advance(id, by: Double(steps))
                wheel = event.timing.stage == .gesture(.ended) ? nil : wheel
                return consumed
            default:
                wheel = nil
                return false
            }
        default:
            wheel = nil
            return false
        }
    }

    private func adjusted(_ id: ID, from fraction: Double, by travel: CGFloat, modifiers: EventModifiers, over targets: Targets) -> Tracking {
        let signed = Double((layoutDirection == .rightToLeft ? -travel : travel) / (metrics.outerRadius * 2))
        let (factor, bypassesAttraction) = theme.adjustment.response(to: modifiers)
        let reached = min(1, max(0, fraction + signed * factor))
        invocation?.adjust(id, onCancel: cancelled) { _, scale in scale.snap(scale.value(at: reached), bypassingAttraction: bypassesAttraction) }
        return invocation?.placement(of: id).map { _ in .adjusting(id, fraction: reached, over: targets) } ?? .invalidated
    }

    // --- [DRAG]

    private func receive(_ transition: Drag.Transition, over targets: Targets) {
        let tracking = drag?.retargeted(to: targets)
        switch (invocation?.hasEnded, transition.phase, transition.sample) {
        case (true?, _, _): break
        case (_, .active, let sample?):
            wheel = nil
            let next = advanced(tracking, with: sample, over: targets)
            drag = invocation?.hasEnded == true ? nil : next
        case (_, .ended, let sample?): release(advanced(tracking, with: sample, over: targets))
        case (_, .ended, nil), (_, .cancelled, _): settle(.cancel)
        case (_, .active, nil), (_, .idle, _), (_, .pending, _): drag = tracking
        }
    }

    private func advanced(_ tracking: Tracking?, with sample: Drag.Sample, over targets: Targets) -> Tracking {
        let location = sample.location
        let pointer = layoutDirection == .rightToLeft ? CGPoint(x: origin.x * 2 - location.x, y: location.y) : location
        return switch tracking {
        case .invalidated?: .invalidated
        case .choosing(let state, _)?: .choosing(state.moving(to: pointer, metrics: metrics).state, over: targets)
        case .adjusting(let id, let fraction, _)?: adjusted(id, from: fraction, by: sample.delta.width, modifiers: sample.modifiers, over: targets)
        case nil:
            highlighted.wrappedValue.flatMap { id in
                enabledIDs.contains(id)
                    ? invocation?.placement(of: id).map { placement in
                        adjusted(id, from: placement.axis.admitted.fraction(of: placement.value.value), by: sample.translation.width, modifiers: sample.modifiers, over: targets)
                    } : nil
            } ?? .choosing(RadialState(origin: origin, slotCount: items.count).moving(to: pointer, metrics: metrics).state, over: targets)
        }
    }

    private func release(_ tracking: Tracking) {
        switch tracking {
        case .adjusting: drag = nil
        case .invalidated: settle(.cancel)
        case .choosing(let state, _):
            let reached = state.currentSlot.flatMap { item(at: $0) }
            let ring = min(max(0, state.ringIndex), ringCount - 1)
            switch (reached, state.release(acceptingOnClick: appearance.acceptsOnClick)) {
            case (let item, .latched):
                drag = nil
                move(to: item?.id, ring: ring)
            case (let item?, .slot): settle(.select(item, ring))
            case (nil, .slot), (_, .cancelled): settle(.cancel)
            }
        }
    }

    // --- [SETTLEMENT]

    private enum Decision {
        case select(RadialMenuItem<ID>?, Int)
        case cancel
    }

    @discardableResult private func settle(_ decision: Decision) -> Bool {
        let result: Invocation.Settlement? =
            switch decision {
            case .cancel: invocation?.end(reverting: true) ?? .cancelled
            case .select(_?, _): invocation?.end(reverting: false) ?? .accepted
            case .select(nil, _): nil
            }
        switch (result, decision) {
        case (.accepted?, .select(let item?, let ring)):
            clear()
            onSelect(item, ring)
            return true
        case (.cancelled?, _):
            cancelled()
            return true
        default: return false
        }
    }

    private func dismiss() -> Bool { drag == nil && settle(.cancel) }

    private func cancelled() {
        clear()
        onCancel()
    }

    private func clear() {
        highlighted.commit(nil)
        (drag, chosenRing, wheel) = (nil, 0, nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var radialMenuAppearance: RadialMenuAppearance = .standard }
