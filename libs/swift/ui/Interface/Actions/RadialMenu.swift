public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RadialMenuItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public var systemImage: String? = nil
    public var role: ButtonRole? = nil
    public var isEnabled: Bool = true
}

public struct RadialMenuAppearance: Hashable, Sendable {
    public static let standard = Self()

    public var highlightScale: CGFloat
    public var minimumHubDiameter: CGFloat?
    public var hubRadiusMultiplier: Double
    public var slotRingFraction: Double

    public init(highlightScale: CGFloat? = nil, minimumHubDiameter: CGFloat? = nil, hubRadiusMultiplier: Double? = nil, slotRingFraction: Double? = nil) {
        self.highlightScale = highlightScale.flatMap(\.positiveFinite) ?? 1.08
        self.minimumHubDiameter = minimumHubDiameter.flatMap(\.nonnegativeFinite)
        self.hubRadiusMultiplier = hubRadiusMultiplier.flatMap(\.positiveFinite) ?? 1.45
        self.slotRingFraction = slotRingFraction.flatMap(\.positiveFinite) ?? 0.52
    }
}

public struct RadialMenu<ID: Hashable & Sendable>: View {
    @MainActor public final class Invocation {
        struct Placement {
            let target: AnyHashable
            let value: EditSession<Double>
            let axis: AdjustableAxis
        }

        private struct Opening {
            var targets: [ID: AnyHashable] = [:]
            var holds: OrderedDictionary<AnyHashable, EditSession<Double>> = [:]
        }

        private let resolve: @MainActor (ID) -> Placement?
        private var opening: Opening? = Opening()

        public init<Target: Hashable>(adjustment: @escaping @MainActor (ID) -> (target: Target, value: EditSession<Double>, axis: AdjustableAxis)?) {
            resolve = { id in adjustment(id).map { Placement(target: AnyHashable($0.target), value: $0.value, axis: $0.axis) } }
        }

        @discardableResult public func end(reverting: Bool) -> Bool {
            let ended = opening.take()
            let isAccepted =
                !reverting
                && ended?.targets.allSatisfy { id, target in resolve(id).map { placed in placed.target == target && ended?.holds[target]?.isCurrent(for: placed.value) == true } == true } == true
            ended?.holds.values.forEach { $0.end(reverting: !isAccepted) }
            return ended != nil
        }

        func placement(of id: ID) -> Placement? { opening.flatMap { _ in resolve(id) } }

        func adjust(_ id: ID, to next: (Double, AdjustableAxis) -> Double?) -> Bool {
            let placed = placement(of: id)
            switch placed.flatMap({ placed in next(placed.value.value, placed.axis).map { (placed, $0) } }) {
            case (let placed, let next)? where next != placed.value.value:
                switch hold(on: placed, for: id) {
                case let hold?:
                    opening?.targets[id] = placed.target
                    opening?.holds[placed.target] = hold
                    hold.set(next)
                    return true
                case nil:
                    end(reverting: true)
                    return false
                }
            case .some, nil: return false
            }
        }

        private func hold(on placed: Placement, for id: ID) -> EditSession<Double>? {
            let target = opening?.targets[id] ?? placed.target
            let hold = opening?.holds[target] ?? placed.value.begin()
            return target == placed.target && hold.isCurrent(for: placed.value) ? hold : nil
        }
    }

    private struct Targets: Equatable {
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
    @State private var scrolled: ID?

    @FocusState private var isFocused: Bool

    @AccessibilityFocusState private var spoken: ID?

    public init(
        items: [RadialMenuItem<ID>?], selection: Binding<ID?>? = nil, invocation: Invocation? = nil, center: RadialMenuItem<ID>? = nil, ringCount: Int = 1, metrics: RadialMetrics = .standard,
        outline: some Shape = Circle(), onSelect: @escaping @MainActor (RadialMenuItem<ID>, Int) -> Void, onCancel: @escaping @MainActor () -> Void = {}
    ) {
        self.items = items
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
    private var enabledSlots: [Int] { items.indices.filter { items[$0]?.isEnabled == true } }
    private var enabledIDs: [ID] { items.compactMap { item in item.flatMap { $0.isEnabled ? $0.id : nil } } }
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
        let steered = focused.onMoveCommand(perform: moves).onKeyPress(keys: [.pageUp, .pageDown], phases: [.down, .repeat], action: turnRing)
        let keyed = steered.onKeyPress(keys: [.return, .space], phases: .down, action: commitKey).onKeyPress(.escape, action: dismissKey)
        let routed = keyed.onRoutedWheel { delivery in scroll(delivery, over: activeSlot) }.escapeAction(isFocused && isEnabled ? dismiss : nil)
        return routed.onChange(of: spoken) { _, id in highlightSpoken(id) }.onChange(of: enabledIDs) { previous, current in keepHighlight(in: current, after: previous) }.accessibilityElement(
            children: .contain)
    }

    private func turnRing(_ press: KeyPress) -> KeyPress.Result { stepRing(press.key == .pageUp ? 1 : -1) ? .handled : .ignored }
    private func commitKey(_: KeyPress) -> KeyPress.Result { commit(drag == nil ? item(at: slot) : nil, ring: ring) ? .handled : .ignored }
    private func dismissKey() -> KeyPress.Result { dismiss() ? .handled : .ignored }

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
        let displayed = outline.path(in: frame).applying(outline.layoutDirectionBehavior.transform(in: frame, for: layoutDirection))
        let targets = Targets(
            slots: items.map { $0?.id }, center: centerItem?.id, enabledSlots: enabledSlots, centerEnabled: enabledCenter != nil, isEnabled: isEnabled, rings: ringCount, metrics: metrics,
            direction: layoutDirection, appearance: appearance, outline: displayed)
        let backdrop = outline.fill(.clear).surface(.panel, in: outline).contentShape(outline).pointerDrag(
            Drag.Configuration(minimumDistance: 0), isEnabled: isEnabled && (targets.centerEnabled || !targets.enabledSlots.isEmpty), shouldBegin: { contact in displayed.contains(contact.start) }
        ) { transition in receive(transition, over: targets) }.onChange(of: targets) { _, targets in drag = drag?.retargeted(to: targets) }
        return ZStack {
            backdrop
            ForEach(positioned, id: \.item.id) { index, item in button(item, slot: index, ring: ring, isHighlighted: activeSlot == index).offset(offset(for: index)) }
            centerHub(activeSlot.flatMap { items[$0] })
        }.frame(width: diameter, height: diameter).contentShape(outline)
    }

    @ContentBuilder private func button(_ item: RadialMenuItem<ID>, slot: Int?, ring: Int, isHighlighted: Bool) -> some View {
        let activeFill = item.role == .destructive ? theme.colors.destructive : theme.colors.accent
        let ink = isEnabled && item.isEnabled ? theme.colors.primary : theme.colors.disabled
        let foreground = isHighlighted ? SwiftUI.Color(theme.colors.foreground(ink, on: activeFill)) : ink.swiftUIColor
        let placed = slot.flatMap { _ in invocation?.placement(of: item.id) }
        let position = ringCount > 1 && slot != nil ? Text("Ring \(ring + 1) of \(ringCount)", bundle: .module) : Text(verbatim: "")
        let control = Button(role: item.role) {
            commit(exchange(&scrolled, with: nil) == item.id ? nil : self.item(at: slot), ring: slot == nil ? 0 : ring)
        } label: {
            VStack(spacing: theme.spacing.xxs) {
                item.systemImage.map { SystemSymbol($0).resolved.image.font(theme.typography.headline).accessibilityHidden(true) }
                Text(item.title).font(theme.typography.caption).lineLimit(1)
            }.foregroundStyle(foreground).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(isHighlighted ? activeFill.swiftUIColor : .clear, in: Capsule())
                .contentShape(.interaction, Capsule())
        }.buttonStyle(.plain).disabled(!item.isEnabled).focusable(false).accessibilityFocused($spoken, equals: item.id).focusVisibleRing(isFocused: isFocused && isHighlighted, in: Capsule())
            .accessibilityAddTraits(isHighlighted ? .isSelected : []).accessibilityValue(placed.map { $0.axis.describe($0.value.value, locale) } ?? position).scaleEffect(
                isHighlighted && motionPolicy.permitsMotion ? appearance.highlightScale : 1
            ).motionAnimation(.micro, value: isHighlighted)
        switch placed {
        case .some: control.accessibilityAdjustableAction { direction in advance(item.id, by: direction == .increment ? 1 : -1) }
        case nil: control
        }
    }

    private func centerHub(_ highlighted: RadialMenuItem<ID>?) -> some View {
        let hub = max(appearance.minimumHubDiameter ?? theme.spacing.xl, metrics.innerRadius * appearance.hubRadiusMultiplier)
        return ZStack {
            Circle().fill(theme.colors.surface).hairlineBorder(theme.colors.border, in: Circle()).allowsHitTesting(false)

            switch (centerItem, highlighted) {
            case (let center?, _): button(center, slot: nil, ring: 0, isHighlighted: isFocused && center.isEnabled && drag == nil && slot == nil).id(center.id)
            case (nil, let item?):
                VStack(spacing: 0) {
                    Text(item.title).font(theme.typography.caption2).foregroundStyle(theme.colors.primary).lineLimit(1)
                    (ringCount > 1 ? Text("Ring \(ring + 1)", bundle: .module) : nil).map { badge in badge.font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).monospacedDigit() }
                }.padding(.horizontal, theme.spacing.xxs).allowsHitTesting(false).accessibilityHidden(true)
            case (nil, nil): Image(systemName: "circle.circle").font(theme.typography.caption).foregroundStyle(theme.colors.muted).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.frame(width: hub, height: hub)
    }

    private func offset(for index: Int) -> CGSize {
        let angle = metrics.sector(at: index, count: items.count).angle * (.pi / 180)
        let radius = (metrics.innerRadius + metrics.outerRadius) * appearance.slotRingFraction
        return CGSize(width: sin(angle) * radius, height: -cos(angle) * radius)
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

    @discardableResult private func advance(_ id: ID, by steps: Double) -> Bool { invocation?.adjust(id) { value, axis in axis.admitted.neighbor(of: value, by: steps) } == true }

    private func scroll(_ delivery: WheelDelivery, over slot: Int?) -> Bool {
        let travel: CGVector =
            switch delivery {
            case .packet(let event, _, _, _):
                switch event.timing.stage {
                case .gesture(.began), .gesture(.changed), .gesture(.ended): event.delta
                case .momentum, .impulse, .preview, .ignored, .gesture(.cancelled): .zero
                }
            case .interrupted: .zero
            }
        let horizontal = layoutDirection == .rightToLeft ? -travel.dx : travel.dx
        let dominant = abs(horizontal) >= abs(travel.dy) ? horizontal : travel.dy
        let target = drag == nil && isEnabled && dominant != 0 ? slot.flatMap { items[$0]?.id } : nil
        let changed = target.flatMap { advance($0, by: dominant > 0 ? 1 : -1) ? $0 : nil }
        scrolled = changed ?? scrolled
        return changed != nil
    }

    private func adjusted(_ id: ID, from fraction: Double, by travel: CGFloat, modifiers: EventModifiers, over targets: Targets) -> Tracking {
        let signed = Double((layoutDirection == .rightToLeft ? -travel : travel) / (metrics.outerRadius * 2))
        let reached = min(1, max(0, fraction + signed * theme.adjustment.factor(for: modifiers)))
        _ = invocation?.adjust(id) { _, axis in axis.admitted.snap(axis.admitted.value(at: reached), bypassingAttraction: theme.adjustment.bypassesAttraction(for: modifiers)) }
        return invocation?.placement(of: id).map { _ in .adjusting(id, fraction: reached, over: targets) } ?? .invalidated
    }

    // --- [DRAG]

    private func receive(_ transition: Drag.Transition, over targets: Targets) {
        let tracking = drag?.retargeted(to: targets)
        switch (transition.phase, transition.sample) {
        case (.active, let sample?): drag = advanced(tracking, with: sample, over: targets)
        case (.ended, let sample?): release(advanced(tracking, with: sample, over: targets))
        case (.ended, nil), (.cancelled, _): cancel()
        case (.active, nil), (.idle, _), (.pending, _): drag = tracking
        }
    }

    private func advanced(_ tracking: Tracking?, with sample: Drag.Sample, over targets: Targets) -> Tracking {
        let location = sample.location
        let pointer = layoutDirection == .rightToLeft ? CGPoint(x: origin.x * 2 - location.x, y: location.y) : location
        let opened = highlighted.wrappedValue.flatMap { id in enabledIDs.contains(id) ? invocation?.placement(of: id).map { (id, $0.axis.admitted.fraction(of: $0.value.value)) } : nil }
        return switch (tracking, opened) {
        case (.invalidated?, _): .invalidated
        case (.choosing(let state, _)?, _): .choosing(state.moving(to: pointer, metrics: metrics).state, over: targets)
        case (.adjusting(let id, let fraction, _)?, _): adjusted(id, from: fraction, by: sample.delta.width, modifiers: sample.modifiers, over: targets)
        case (nil, let (id, fraction)?): adjusted(id, from: fraction, by: sample.translation.width, modifiers: sample.modifiers, over: targets)
        case (nil, nil): .choosing(RadialState(origin: origin, slotCount: items.count).moving(to: pointer, metrics: metrics).state, over: targets)
        }
    }

    private func release(_ tracking: Tracking) {
        switch tracking {
        case .adjusting: drag = nil
        case .invalidated: cancel()
        case .choosing(let state, _):
            let reached = state.cancelled ? nil : item(at: state.currentSlot)
            switch reached {
            case let item?:
                clear()
                commit(item, ring: min(max(0, state.ringIndex), ringCount - 1))
            case nil: cancel()
            }
        }
    }

    // --- [SETTLEMENT]

    @discardableResult private func commit(_ item: RadialMenuItem<ID>?, ring: Int) -> Bool {
        switch item {
        case let item?:
            invocation?.end(reverting: false)
            onSelect(item, ring)
            return true
        case nil: return false
        }
    }

    private func dismiss() -> Bool {
        switch drag {
        case nil:
            cancel()
            return true
        case .some: return false
        }
    }

    private func cancel() {
        clear()
        invocation?.end(reverting: true)
        onCancel()
    }

    private func clear() {
        highlighted.commit(nil)
        (drag, chosenRing, scrolled) = (nil, 0, nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var radialMenuAppearance: RadialMenuAppearance = .standard }
