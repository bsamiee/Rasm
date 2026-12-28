public import Foundation
internal import MemberwiseInit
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

    public init(highlightScale: CGFloat = 1.08, minimumHubDiameter: CGFloat? = nil, hubRadiusMultiplier: Double = 1.45, slotRingFraction: Double = 0.52) {
        self.highlightScale = highlightScale.positiveFinite ?? 1.08
        self.minimumHubDiameter = minimumHubDiameter.flatMap(\.nonnegativeFinite)
        self.hubRadiusMultiplier = hubRadiusMultiplier.positiveFinite ?? 1.45
        self.slotRingFraction = slotRingFraction.positiveFinite ?? 0.52
    }
}

public struct RadialMenu<ID: Hashable & Sendable>: View {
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
        case active(RadialState, Targets)
        case invalidated

        var state: RadialState? {
            switch self {
            case .active(let state, _): state
            case .invalidated: nil
            }
        }

        func compared(to targets: Targets) -> Self {
            switch self {
            case .active(_, let original) where original != targets: .invalidated
            default: self
            }
        }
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

    @State private var drag: Tracking?
    @State private var chosen: ID?
    @State private var chosenRing = 0
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var spoken: ID?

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
    }

    private var origin: CGPoint { CGPoint(x: metrics.outerRadius, y: metrics.outerRadius) }

    private var availableSlots: [Int] { items.indices.filter { items[$0]?.isEnabled == true } }

    private var slot: Int? { drag.map { $0.state?.currentSlot } ?? chosen.flatMap { id in items.firstIndex { $0?.id == id } } }

    private var ring: Int { min(max(0, drag?.state?.ringIndex ?? chosenRing), ringCount - 1) }

    private var resting: RadialState { RadialState(origin: origin, slotCount: items.count, currentSlot: slot, ringIndex: ring) }

    // --- [PRESENTATION]

    public var body: some View {
        let diameter = metrics.outerRadius * 2
        let activeSlot = slot.flatMap { index in items.indices.contains(index) && items[index]?.isEnabled == true ? index : nil }
        let menu = slots(diameter: diameter, activeSlot: activeSlot)
        let keyboard = menu.focusable(isEnabled, interactions: .edit).focused($isFocused).defaultFocus($isFocused, true).focusEffectDisabled().onMoveCommand(perform: step).onKeyPress(
            keys: [.pageUp, .pageDown], phases: [.down, .repeat]
        ) { press in stepRing(press.key == .pageUp ? 1 : -1) ? .handled : .ignored }.onKeyPress(keys: [.return, .space], phases: .down) { _ in
            drag == nil && commit(slot, ring: ring) ? .handled : .ignored
        }.onKeyPress(.escape) {
            switch drag {
            case nil:
                cancel()
                return .handled
            case .some: return .ignored
            }
        }
        return keyboard.onChange(of: spoken) { _, id in
            switch id {
            case let id? where id == centerItem?.id: (chosen, chosenRing) = (nil, 0)
            case let id? where items.contains { $0?.isEnabled == true && $0?.id == id }: chosen = id
            case .some, nil: break
            }
        }.onChange(of: availableSlots.compactMap { items[$0]?.id }) { previous, current in move(to: RovingFocus.reconcile(in: current, current: chosen, previousOrder: previous), ring: chosenRing) }
            .accessibilityElement(children: .contain)
    }

    private func slots(diameter: CGFloat, activeSlot: Int?) -> some View {
        let frame = CGRect(origin: .zero, size: CGSize(width: diameter, height: diameter))
        let positioned = items.enumerated().compactMap { index, item in item.map { (slot: index, item: $0) } }
        let targets = Targets(
            slots: items.map { $0?.id }, center: centerItem?.id, enabledSlots: availableSlots, centerEnabled: centerItem?.isEnabled == true, isEnabled: isEnabled, rings: ringCount, metrics: metrics,
            direction: layoutDirection, appearance: appearance, outline: outline.path(in: frame))
        let handlesInteraction = isEnabled && (targets.centerEnabled || !targets.enabledSlots.isEmpty)
        let backdrop = outline.fill(.clear).surface(.panel, in: outline).contentShape(outline).pointerDrag(
            Drag.Configuration(minimumDistance: 0), isEnabled: handlesInteraction, shouldBegin: { point in targets.outline.contains(point) }
        ) { transition in handleDrag(transition, over: targets) }.onChange(of: targets) { _, targets in drag = drag.map { $0.compared(to: targets) } }
        return ZStack {
            backdrop
            ForEach(positioned, id: \.item.id) { index, item in button(item, slot: index, ring: ring, highlighted: activeSlot == index).offset(offset(for: index)) }
            centerHub(highlighted: activeSlot.flatMap { items[$0] })
        }.frame(width: diameter, height: diameter).contentShape(outline)
    }

    private func button(_ item: RadialMenuItem<ID>, slot: Int?, ring: Int, highlighted: Bool) -> some View {
        let activeFill = item.role == .destructive ? theme.colors.destructive : theme.colors.accent
        let ink = isEnabled && item.isEnabled ? theme.colors.primary : theme.colors.disabled
        let foreground = highlighted ? SwiftUI.Color(theme.colors.foreground(ink, on: activeFill)) : ink.swiftUIColor
        return Button(role: item.role) {
            _ = commit(slot, ring: slot == nil ? 0 : ring)
        } label: {
            VStack(spacing: theme.spacing.xxs) {
                item.systemImage.map { SystemSymbol($0).resolved.font(theme.typography.headline).accessibilityHidden(true) }
                Text(item.title).font(theme.typography.caption).lineLimit(1)
            }.foregroundStyle(foreground).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(highlighted ? activeFill.swiftUIColor : .clear, in: Capsule())
                .contentShape(.interaction, Capsule())
        }.buttonStyle(.plain).disabled(!item.isEnabled).focusable(false).accessibilityFocused($spoken, equals: item.id).focusVisibleRing(isFocused: isFocused && highlighted, in: Capsule())
            .accessibilityAddTraits(highlighted ? .isSelected : []).accessibilityValue(ringCount > 1 && slot != nil ? Text("Ring \(ring + 1) of \(ringCount)", bundle: .module) : Text(verbatim: ""))
            .scaleEffect(highlighted && motionPolicy.permitsMotion ? appearance.highlightScale : 1).motionAnimation(.micro, value: highlighted)
    }

    private func centerHub(highlighted: RadialMenuItem<ID>?) -> some View {
        let hub = max(appearance.minimumHubDiameter ?? theme.spacing.xl, metrics.innerRadius * appearance.hubRadiusMultiplier)
        return ZStack {
            Circle().fill(theme.colors.surface).hairlineBorder(theme.colors.border, in: Circle()).allowsHitTesting(false)

            switch (centerItem, highlighted) {
            case (let center?, _): button(center, slot: nil, ring: 0, highlighted: isFocused && center.isEnabled && drag == nil && slot == nil).id(center.id)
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

    // --- [SELECTION]

    private func move(to id: ID?, ring: Int) {
        (chosen, chosenRing) = (id, ring)
        spoken = spoken.flatMap { _ in id ?? (centerItem?.isEnabled == true ? centerItem?.id : nil) }
    }

    private func move(to next: RadialState) { move(to: next.currentSlot.flatMap { items[$0]?.id }, ring: next.ringIndex) }

    private func handleDrag(_ transition: Drag.Transition, over targets: Targets) {
        func move(_ state: RadialState, with sample: Drag.Sample) -> (state: RadialState, outcome: RadialOutcome) {
            let location = sample.location
            let point = layoutDirection == .rightToLeft ? CGPoint(x: origin.x * 2 - location.x, y: location.y) : location
            return state.moving(to: point, metrics: metrics)
        }
        switch (drag.map { $0.compared(to: targets) }, transition.phase, transition.sample) {
        case (.invalidated?, .active, _): drag = .invalidated
        case (let tracking, .active, let sample?):
            let state = tracking?.state ?? RadialState(origin: origin, slotCount: items.count)
            drag = .active(move(state, with: sample).state, targets)
        case (.active(let state, _)?, .ended, let sample?):
            let step = move(state, with: sample)
            (drag, chosen, chosenRing) = (nil, nil, 0)
            let didCommit = step.outcome != .cancelled && commit(step.state.currentSlot, ring: min(max(0, step.state.ringIndex), ringCount - 1))
            (isEnabled && !didCommit ? onCancel : nil)?()
        case (_, .ended, _), (_, .cancelled, _): cancel()
        case (_, .idle, _), (_, .pending, _), (_, .active, nil): break
        }
    }

    private func step(_ direction: MoveCommandDirection) {
        let heading: Double? =
            switch (direction, layoutDirection) {
            case (.up, _): 0
            case (.right, .leftToRight), (.left, .rightToLeft): 90
            case (.down, _): 180
            case (.left, .leftToRight), (.right, .rightToLeft): 270
            @unknown default: nil
            }
        switch (drag, heading) {
        case (nil, let heading?) where isEnabled: move(to: resting.stepping(toward: heading, hasCenter: centerItem?.isEnabled == true, eligibleSlots: availableSlots, metrics: metrics))
        default: break
        }
    }

    private func stepRing(_ delta: Int) -> Bool {
        switch drag {
        case nil where isEnabled && ringCount > 1:
            let state = resting
            let next = state.stepping(ringDelta: delta, maxRings: ringCount, eligibleSlots: availableSlots, metrics: metrics)
            move(to: next)
            return next.ringIndex != state.ringIndex || next.currentSlot != state.currentSlot
        case nil, .some: return false
        }
    }

    private func commit(_ slot: Int?, ring: Int) -> Bool {
        let candidate: RadialMenuItem<ID>? =
            switch slot {
            case let slot? where items.indices.contains(slot): items[slot]
            case .some: nil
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
        (drag, chosen, chosenRing) = (nil, nil, 0)
        onCancel()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var radialMenuAppearance: RadialMenuAppearance = .standard }
