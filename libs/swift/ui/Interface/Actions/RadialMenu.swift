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

    private let items: [RadialMenuItem<ID>?]
    private let centerItem: RadialMenuItem<ID>?
    private let metrics: RadialMetrics
    private let outline: AnyShape
    private let onSelect: @MainActor (RadialMenuItem<ID>, Int) -> Void
    private let onCancel: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var selection: Selection
    @FocusState private var isFocused: Bool

    public init(
        items: [RadialMenuItem<ID>?], center: RadialMenuItem<ID>? = nil, metrics: RadialMetrics = .standard, outline: some Shape = Circle(),
        onSelect: @escaping @MainActor (RadialMenuItem<ID>, Int) -> Void, onCancel: @escaping @MainActor () -> Void = {}
    ) {
        self.items = items
        centerItem = center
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
        let active = activeSlot.flatMap { items[$0] }
        let handlesInteraction = isEnabled && (!availableSlots.isEmpty || centerItem?.isEnabled == true)

        ZStack {
            outline.fill(.clear).surface(.panel, in: outline).contentShape(outline).pointerDrag(
                Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true), isEnabled: handlesInteraction,
                shouldBegin: { point in outline.path(in: CGRect(origin: .zero, size: CGSize(width: diameter, height: diameter))).contains(point) }, onTransition: handleDrag)

            ForEach(items.enumerated(), id: \.offset) { index, item in item.map { button($0, slot: index, highlighted: activeSlot == index).offset(offset(for: index)) } }

            centerHub(highlighted: active)
        }.frame(width: diameter, height: diameter).contentShape(outline).focusable(handlesInteraction).focused($isFocused).focusSection().onMoveCommand(perform: step).onKeyPress(.return) {
            switch selection {
            case .resting(let state): commit(state.currentSlot, ring: state.ringIndex) ? .handled : .ignored
            case .dragging: .ignored
            }
        }.onKeyPress(.escape) {
            switch selection {
            case .resting:
                cancel();
                return .handled
            case .dragging: return .ignored
            }
        }.onChange(of: items) { selection = .resting(idle) }.onChange(of: centerItem) { selection = .resting(idle) }.onChange(of: metrics) { selection = .resting(idle) }.accessibilityElement(
            children: .contain)
    }

    private func button(_ item: RadialMenuItem<ID>, slot: Int?, highlighted: Bool) -> some View {
        let activeFill = item.role == .destructive ? theme.colors.destructive : theme.colors.accent
        let ink = isEnabled && item.isEnabled ? theme.colors.primary : theme.colors.disabled
        let foreground = highlighted ? SwiftUI.Color(theme.colors.foreground(ink, on: activeFill)) : ink.swiftUIColor

        return Button(role: item.role) {
            _ = commit(slot, ring: 0)
        } label: {
            VStack(spacing: theme.spacing.xxs) {
                item.systemImage.map { SystemSymbol($0).resolved.image.font(theme.typography.headline).accessibilityHidden(true) }
                Text(item.title).font(theme.typography.caption).lineLimit(1)
            }.foregroundStyle(foreground).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(Capsule().fill(highlighted ? activeFill.swiftUIColor : .clear))
                .contentShape(.interaction, Capsule())
        }.buttonStyle(.plain).disabled(!item.isEnabled).accessibilityAddTraits(highlighted ? .isSelected : []).scaleEffect(highlighted && motionPolicy.permitsSpatialMotion ? 1.08 : 1).motionAnimation(
            .micro, value: highlighted)
    }

    private func centerHub(highlighted: RadialMenuItem<ID>?) -> some View {
        let hub = max(24, metrics.innerRadius * 1.45)
        return ZStack {
            Circle().fill(theme.colors.surface).hairlineBorder(theme.colors.border, in: Circle()).allowsHitTesting(false)

            switch (centerItem, highlighted) {
            case (let center?, _): button(center, slot: nil, highlighted: false)
            case (nil, let item?):
                Text(item.title).font(theme.typography.caption2).foregroundStyle(theme.colors.primary).lineLimit(1).padding(.horizontal, theme.spacing.xxs).allowsHitTesting(false).accessibilityHidden(
                    true)
            case (nil, nil): Image(systemName: "circle.circle").font(theme.typography.caption).foregroundStyle(theme.colors.muted).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.frame(width: hub, height: hub)
    }

    // --- [SELECTION]

    private func offset(for index: Int) -> CGSize {
        let angle = angle(for: index) * (.pi / 180)
        let radius = (metrics.innerRadius + metrics.outerRadius) * 0.52
        let x = sin(angle) * radius
        return CGSize(width: layoutDirection == .rightToLeft ? -x : x, height: -cos(angle) * radius)
    }

    private func angle(for index: Int) -> Double { metrics.sector(at: index, count: items.count).angle }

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
                    case .slot(let index, let ring): commit(index, ring: ring)
                    case .resumeCurrent: commit(step.state.currentSlot, ring: step.state.ringIndex)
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
        let offset: Int? =
            switch direction {
            case .right: layoutDirection == .rightToLeft ? -1 : 1
            case .left: layoutDirection == .rightToLeft ? 1 : -1
            case .up: -1
            case .down: 1
            @unknown default: nil
            }
        switch (isEnabled, selection, offset) {
        case (true, .resting(let state), let offset?):
            RovingFocus.step(in: availableSlots, current: state.currentSlot, offset: offset, boundary: .wrap).map { next in
                let angle = angle(for: next)
                selection = .resting(RadialState(origin: origin, slotCount: items.count, lastAngleDegrees: angle, unwrappedAngleDegrees: angle, currentSlot: next))
            }
        default: break
        }
    }

    private func commit(_ slot: Int?, ring: Int) -> Bool {
        let candidate =
            switch slot {
            case let slot? where items.indices.contains(slot): items[slot]
            case .some: nil as RadialMenuItem<ID>?
            case nil: centerItem
            }
        return candidate.flatMap { item in isEnabled && item.isEnabled ? item : nil }.map { item in
            onSelect(item, ring)
            return true
        } ?? false
    }

    private func cancel() {
        selection = .resting(idle)
        onCancel()
    }
}
