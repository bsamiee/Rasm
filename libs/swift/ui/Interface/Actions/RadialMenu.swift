public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct RadialMenuItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let systemImage: String?
    public let role: ButtonRole?
    public let isEnabled: Bool

    public init(id: ID, title: LocalizedStringResource, systemImage: String? = nil, role: ButtonRole? = nil, isEnabled: Bool = true) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.isEnabled = isEnabled
    }
}

public struct RadialMenuAppearance: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var highlightScale: CGFloat
    public var minimumHubDiameter: CGFloat?
    public var hubRadiusMultiplier: Double
    public var slotRingFraction: Double

    public init(highlightScale: CGFloat = 1.08, minimumHubDiameter: CGFloat? = nil, hubRadiusMultiplier: Double = 1.45, slotRingFraction: Double = 0.52) {
        self.highlightScale = highlightScale.isFinite && highlightScale > 0 ? highlightScale : 1.08
        self.minimumHubDiameter = minimumHubDiameter.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.hubRadiusMultiplier = hubRadiusMultiplier.isFinite && hubRadiusMultiplier > 0 ? hubRadiusMultiplier : 1.45
        self.slotRingFraction = slotRingFraction.isFinite && slotRingFraction > 0 ? slotRingFraction : 0.52
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var radialMenuAppearance: RadialMenuAppearance = .standard }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RadialMenu<ID: Hashable & Sendable>: View {
    // --- [STATE]

    private enum Selection {
        case resting(RadialState)
        case dragging(RadialState)

        var state: RadialState {
            switch self {
            case .resting(let state), .dragging(let state): state
            }
        }
    }

    private enum FocusTarget: Hashable {
        case slot(Int)
        case center
    }

    private let items: [RadialMenuItem<ID>?]
    private let centerItem: RadialMenuItem<ID>?
    private let ringCount: Int
    private let metrics: RadialMetrics
    private let outline: AnyShape
    private let onSelect: @MainActor (RadialMenuItem<ID>, Int) -> Void
    private let onCancel: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.radialMenuAppearance) private var appearance
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var selection: Selection
    @FocusState private var focusedTarget: FocusTarget?
    @AccessibilityFocusState private var accessibilityFocus: FocusTarget?

    public init(
        items: [RadialMenuItem<ID>?], center: RadialMenuItem<ID>? = nil, ringCount: Int = 1, metrics: RadialMetrics = .standard, outline: some Shape = Circle(),
        onSelect: @escaping @MainActor (RadialMenuItem<ID>, Int) -> Void, onCancel: @escaping @MainActor () -> Void = {}
    ) {
        self.items = items
        centerItem = center
        self.ringCount = max(1, ringCount)
        self.metrics = metrics
        self.outline = AnyShape(outline)
        self.onSelect = onSelect
        self.onCancel = onCancel
        _selection = State(initialValue: .resting(RadialState(origin: CGPoint(x: metrics.outerRadius, y: metrics.outerRadius), slotCount: items.count)))
    }

    // --- [PRESENTATION]

    private var origin: CGPoint { CGPoint(x: metrics.outerRadius, y: metrics.outerRadius) }

    private var idle: RadialState { RadialState(origin: origin, slotCount: items.count) }

    private var availableSlots: [Int] { items.indices.filter { items[$0]?.isEnabled == true } }

    public var body: some View {
        let diameter = metrics.outerRadius * 2
        let activeSlot = selection.state.currentSlot.flatMap { availableSlots.contains($0) ? $0 : nil }
        let activeRing = min(max(0, selection.state.ringIndex), ringCount - 1)
        let menu = ring(diameter: diameter, activeSlot: activeSlot, activeRing: activeRing)
        let keyboard = menu.focusSection().onMoveCommand(perform: step).onKeyPress(keys: [.pageUp, .pageDown], phases: [.down, .repeat]) { press in
            stepRing(press.key == .pageUp ? 1 : -1) ? .handled : .ignored
        }.onKeyPress(.return) {
            switch selection {
            case .resting(let state):
                let targetSlot: Int? =
                    switch focusedTarget {
                    case .slot(let index): index
                    case .center: nil
                    case nil: state.currentSlot
                    }
                return commit(targetSlot, ring: min(max(0, state.ringIndex), ringCount - 1)) ? .handled : .ignored
            case .dragging: return .ignored
            }
        }.onKeyPress(.escape) {
            switch selection {
            case .resting:
                cancel()
                return .handled
            case .dragging: return .ignored
            }
        }
        let focus = keyboard.onChange(of: focusedTarget) { _, target in
            syncSelection(for: target)
            accessibilityFocus = target
        }.onChange(of: accessibilityFocus) { _, target in
            syncSelection(for: target)
            focusedTarget = target
        }
        return focus.onChange(of: items) { previous, current in reconcileItems(from: previous, to: current) }.onChange(of: centerItem) { _, current in
            switch (focusedTarget, current?.isEnabled) {
            case (.center, false), (.center, nil):
                let fallback = availableSlots.first.map(FocusTarget.slot)
                focusedTarget = fallback
                accessibilityFocus = fallback
                syncSelection(for: fallback)
            default: break
            }
        }.onChange(of: metrics) { selection = .resting(idle) }.accessibilityElement(children: .contain)
    }

    private func ring(diameter: CGFloat, activeSlot: Int?, activeRing: Int) -> some View {
        let frame = CGRect(origin: .zero, size: CGSize(width: diameter, height: diameter))
        let handlesInteraction = isEnabled && (!availableSlots.isEmpty || centerItem?.isEnabled == true)
        let backdrop = outline.fill(.clear).surface(.panel, in: outline).contentShape(outline).pointerDrag(
            Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true), isEnabled: handlesInteraction, shouldBegin: { point in outline.path(in: frame).contains(point) },
            onTransition: handleDrag)
        return ZStack {
            backdrop
            ForEach(items.enumerated(), id: \.offset) { index, item in item.map { button($0, slot: index, ring: activeRing, highlighted: activeSlot == index).offset(offset(for: index)) } }
            centerHub(highlighted: activeSlot.flatMap { items[$0] }, activeRing: activeRing)
        }.frame(width: diameter, height: diameter).contentShape(outline)
    }

    private func button(_ item: RadialMenuItem<ID>, slot: Int?, ring: Int, highlighted: Bool) -> some View {
        let activeFill = item.role == .destructive ? theme.colors.destructive : theme.colors.accent
        let ink = isEnabled && item.isEnabled ? theme.colors.primary : theme.colors.disabled
        let foreground = highlighted ? SwiftUI.Color(theme.colors.foreground(ink, on: activeFill)) : ink.swiftUIColor
        let target: FocusTarget = slot.map(FocusTarget.slot) ?? .center
        let isTargetFocused = focusedTarget == target

        return Button(role: item.role) {
            _ = commit(slot, ring: slot == nil ? 0 : ring)
        } label: {
            VStack(spacing: theme.spacing.xxs) {
                item.systemImage.map { SystemSymbol($0).resolved.image.font(theme.typography.headline).accessibilityHidden(true) }
                Text(item.title).font(theme.typography.caption).lineLimit(1)
            }.foregroundStyle(foreground).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(highlighted ? activeFill.swiftUIColor : .clear, in: Capsule())
                .contentShape(.interaction, Capsule())
        }.buttonStyle(.plain).disabled(!item.isEnabled).focused($focusedTarget, equals: target).accessibilityFocused($accessibilityFocus, equals: target).focusEffectDisabled().focusVisibleRing(
            isFocused: isTargetFocused, in: Capsule()
        ).accessibilityAddTraits(highlighted ? .isSelected : []).accessibilityValue(ringCount > 1 && slot != nil ? Text("Ring \(ring + 1) of \(ringCount)", bundle: .module) : Text(verbatim: ""))
            .scaleEffect(highlighted && motionPolicy.permitsSpatialMotion ? appearance.highlightScale : 1).motionAnimation(.micro, value: highlighted)
    }

    private func centerHub(highlighted: RadialMenuItem<ID>?, activeRing: Int) -> some View {
        let hub = max(appearance.minimumHubDiameter ?? theme.spacing.xl, metrics.innerRadius * appearance.hubRadiusMultiplier)
        return ZStack {
            Circle().fill(theme.colors.surface).hairlineBorder(theme.colors.border, in: Circle()).allowsHitTesting(false)

            switch (centerItem, highlighted) {
            case (let center?, _): button(center, slot: nil, ring: 0, highlighted: focusedTarget == .center)
            case (nil, let item?):
                VStack(spacing: 0) {
                    Text(item.title).font(theme.typography.caption2).foregroundStyle(theme.colors.primary).lineLimit(1)
                    (ringCount > 1 ? Text("Ring \(activeRing + 1)", bundle: .module) : nil).map { badge in
                        badge.font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).monospacedDigit()
                    }
                }.padding(.horizontal, theme.spacing.xxs).allowsHitTesting(false).accessibilityHidden(true)
            case (nil, nil): Image(systemName: "circle.circle").font(theme.typography.caption).foregroundStyle(theme.colors.muted).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.frame(width: hub, height: hub)
    }

    // --- [SELECTION]

    private func offset(for index: Int) -> CGSize {
        let angle = angle(for: index) * (.pi / 180)
        let radius = (metrics.innerRadius + metrics.outerRadius) * appearance.slotRingFraction
        let x = sin(angle) * radius
        return CGSize(width: layoutDirection == .rightToLeft ? -x : x, height: -cos(angle) * radius)
    }

    private func angle(for index: Int) -> Double { metrics.sector(at: index, count: items.count).angle }

    private func syncSelection(for target: FocusTarget?) {
        switch (selection, target) {
        case (.resting(let state), .slot(let index)) where availableSlots.contains(index):
            let angle = angle(for: index)
            let clampedRing = min(max(0, state.ringIndex), ringCount - 1)
            selection = .resting(
                RadialState(
                    origin: origin, slotCount: items.count, lastAngleDegrees: angle, unwrappedAngleDegrees: angle, currentSlot: index, ringIndex: clampedRing,
                    maxVisitedRing: max(state.maxVisitedRing, clampedRing)))
        case (.resting(let state), .center):
            selection = .resting(RadialState(origin: origin, slotCount: items.count, lastAngleDegrees: state.lastAngleDegrees, unwrappedAngleDegrees: state.unwrappedAngleDegrees, currentSlot: nil))
        default: break
        }
    }

    private func reconcileItems(from previous: [RadialMenuItem<ID>?], to current: [RadialMenuItem<ID>?]) {
        let activeID = selection.state.currentSlot.flatMap { previous.indices.contains($0) ? previous[$0]?.id : nil }
        let priorOrder = previous.compactMap { $0?.isEnabled == true ? $0?.id : nil }
        let currentOrder = current.compactMap { $0?.isEnabled == true ? $0?.id : nil }
        let nextID = RovingFocus.reconcile(in: currentOrder, current: activeID, previousOrder: priorOrder)
        let nextSlot = nextID.flatMap { id in current.firstIndex { $0?.id == id && $0?.isEnabled == true } }
        let ring = min(max(0, selection.state.ringIndex), ringCount - 1)
        let angle = nextSlot.map { metrics.sector(at: $0, count: max(1, current.count)).angle }
        selection = .resting(
            RadialState(origin: origin, slotCount: current.count, lastAngleDegrees: angle, unwrappedAngleDegrees: angle ?? 0, currentSlot: nextSlot, ringIndex: ring, maxVisitedRing: ring))
        switch focusedTarget {
        case .slot:
            let nextFocus = nextSlot.map(FocusTarget.slot) ?? (centerItem?.isEnabled == true ? .center : nil)
            focusedTarget = nextFocus
            accessibilityFocus = nextFocus
        default: break
        }
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?), (.ended, let sample?):
            let location = sample.location
            let point = layoutDirection == .rightToLeft ? CGPoint(x: origin.x * 2 - location.x, y: location.y) : location
            let initial: RadialState =
                switch selection {
                case .resting: idle
                case .dragging(let state): state
                }
            let step = initial.moving(to: point, metrics: metrics)

            switch transition.phase {
            case .active: selection = .dragging(step.state)
            case .ended:
                selection = .resting(idle)
                let didCommit =
                    switch step.outcome {
                    case .slot(let index, let ring): commit(index, ring: min(max(0, ring), ringCount - 1))
                    case .resumeCurrent: commit(step.state.currentSlot, ring: min(max(0, step.state.ringIndex), ringCount - 1))
                    case .center: commit(nil, ring: 0)
                    case .cancelled: false
                    }
                switch (didCommit, isEnabled) {
                case (false, true): onCancel()
                default: break
                }
            case .idle, .pending, .cancelled: break
            }
        case (.cancelled, _): cancel()
        case (.idle, _), (.pending, _), (.active, nil), (.ended, nil): break
        }
    }

    private func step(_ direction: MoveCommandDirection) {
        switch (isEnabled, selection) {
        case (true, .resting(let state)):
            switch direction {
            case .right, .left:
                let rawOffset = direction == .right ? 1 : -1
                let offset = layoutDirection == .rightToLeft ? -rawOffset : rawOffset
                let next = state.stepping(slotOffset: offset, maxRings: ringCount, eligibleSlots: availableSlots, metrics: metrics)
                selection = .resting(next)
                let focus = next.currentSlot.map(FocusTarget.slot)
                focusedTarget = focus
                accessibilityFocus = focus
            case .up:
                switch (focusedTarget, ringCount > 1) {
                case (.center, _) where !availableSlots.isEmpty:
                    let next = state.stepping(slotOffset: 0, ringDelta: 0, maxRings: ringCount, eligibleSlots: availableSlots, metrics: metrics)
                    selection = .resting(next)
                    let focus = next.currentSlot.map(FocusTarget.slot)
                    focusedTarget = focus
                    accessibilityFocus = focus
                case (_, true): _ = stepRing(1)
                case (_, false):
                    let next = state.stepping(slotOffset: -1, maxRings: ringCount, eligibleSlots: availableSlots, metrics: metrics)
                    selection = .resting(next)
                    let focus = next.currentSlot.map(FocusTarget.slot)
                    focusedTarget = focus
                    accessibilityFocus = focus
                }
            case .down:
                switch (state.ringIndex, ringCount > 1, centerItem?.isEnabled == true) {
                case (1..., true, _): _ = stepRing(-1)
                case (0, _, true) where focusedTarget != .center:
                    selection = .resting(
                        RadialState(origin: origin, slotCount: items.count, lastAngleDegrees: state.lastAngleDegrees, unwrappedAngleDegrees: state.unwrappedAngleDegrees, currentSlot: nil))
                    focusedTarget = .center
                    accessibilityFocus = .center
                case (_, false, _):
                    let next = state.stepping(slotOffset: 1, maxRings: ringCount, eligibleSlots: availableSlots, metrics: metrics)
                    selection = .resting(next)
                    let focus = next.currentSlot.map(FocusTarget.slot)
                    focusedTarget = focus
                    accessibilityFocus = focus
                default: break
                }
            @unknown default: break
            }
        default: break
        }
    }

    @discardableResult private func stepRing(_ delta: Int) -> Bool {
        switch (isEnabled && ringCount > 1, selection) {
        case (true, .resting(let state)):
            let next = state.stepping(slotOffset: 0, ringDelta: delta, maxRings: ringCount, eligibleSlots: availableSlots, metrics: metrics)
            let changed = next.ringIndex != state.ringIndex || next.currentSlot != state.currentSlot
            selection = .resting(next)
            let focus = next.currentSlot.map(FocusTarget.slot)
            focusedTarget = focus
            accessibilityFocus = focus
            return changed
        default: return false
        }
    }

    private func commit(_ slot: Int?, ring: Int) -> Bool {
        let candidate =
            switch slot {
            case let slot? where items.indices.contains(slot): items[slot]
            case .some: nil as RadialMenuItem<ID>?
            case nil: centerItem
            }
        switch candidate {
        case let item? where isEnabled && item.isEnabled:
            onSelect(item, ring)
            return true
        default: return false
        }
    }

    private func cancel() {
        selection = .resting(idle)
        onCancel()
    }
}
