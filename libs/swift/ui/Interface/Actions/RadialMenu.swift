internal import Appearance
public import Foundation
internal import Interaction
internal import Motion
internal import Pointer
public import SwiftUI
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct RadialMenuItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let systemImage: String?
    public let role: ButtonRole?
    public let isEnabled: Bool

    public init(
        id: ID,
        title: LocalizedStringResource,
        systemImage: String? = nil,
        role: ButtonRole? = nil,
        isEnabled: Bool = true,
    ) {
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

    private let items: [RadialMenuItem<ID>]
    private let metrics: RadialMetrics
    private let onSelect: @MainActor (RadialMenuItem<ID>) -> Void
    private let onCancel: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled

    @State private var radialState: RadialState

    public init(
        items: [RadialMenuItem<ID>],
        metrics: RadialMetrics = .standard,
        onSelect: @escaping @MainActor (RadialMenuItem<ID>) -> Void,
        onCancel: @escaping @MainActor () -> Void = {},
    ) {
        self.items = items
        self.metrics = metrics
        self.onSelect = onSelect
        self.onCancel = onCancel
        let center = CGPoint(x: metrics.outerRadius, y: metrics.outerRadius)
        _radialState = State(initialValue: RadialState(origin: center, slotCount: max(1, items.count)))
    }

    // --- [BODY]

    public var body: some View {
        let diameter = metrics.outerRadius * 2
        let center = CGPoint(x: metrics.outerRadius, y: metrics.outerRadius)
        let activeIndex = radialState.currentSlot.flatMap { slot in items.indices.contains(slot) ? slot : nil }

        ZStack {
            Circle()
                .fill(.clear)
                .frame(width: diameter, height: diameter)
                .surface(.panel, in: Circle())

            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                radialSlotView(item, index: index, isSelected: activeIndex == index)
            }

            centerHub(activeItem: activeIndex.map { index in items[index] })
        }
        .frame(width: diameter, height: diameter)
        .pointerDrag(
            Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true),
            isEnabled: isEnabled && !items.isEmpty,
        ) { transition in
            handleDrag(transition, center: center)
        }
        .focusable(isEnabled && !items.isEmpty)
        .onMoveCommand { direction in
            stepSelection(direction: direction, center: center)
        }
        .onKeyPress(.return) {
            commitCurrentSelection() ? .handled : .ignored
        }
        .onKeyPress(.escape) {
            cancelSelection(center: center)
            return .handled
        }
        .onChange(of: items.count) { _, count in
            radialState = RadialState(origin: center, slotCount: max(1, count))
        }
        .accessibilityElement(children: .contain)
    }

    private func radialSlotView(
        _ item: RadialMenuItem<ID>,
        index: Int,
        isSelected: Bool,
    ) -> some View {
        let count = max(1, items.count)
        let angleDegrees = (360.0 / Double(count)) * Double(index)
        let radians = angleDegrees * (.pi / 180.0)
        let orbitRadius = (metrics.innerRadius + metrics.outerRadius) * 0.52
        let slotOffset = CGSize(
            width: sin(radians) * orbitRadius,
            height: -cos(radians) * orbitRadius,
        )
        let isDestructive = item.role == .destructive
        let activeFill = isDestructive ? theme.colors.destructive : theme.colors.accent

        return Button {
            guard item.isEnabled else { return }
            onSelect(item)
        } label: {
            VStack(spacing: theme.spacing.xxs) {
                if let systemImage = item.systemImage {
                    Image(systemName: systemImage)
                        .font(theme.typography.headline)
                        .accessibilityHidden(true)
                }
                Text(item.title)
                    .font(theme.typography.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(
                isSelected
                    ? AnyShapeStyle(theme.colors.foreground(theme.colors.primary, on: activeFill))
                    : AnyShapeStyle(item.isEnabled ? theme.colors.primary : theme.colors.disabled)
            )
            .padding(.horizontal, theme.spacing.xs)
            .padding(.vertical, theme.spacing.xxs)
            .background {
                Capsule()
                    .fill(isSelected ? AnyShapeStyle(activeFill) : AnyShapeStyle(.clear))
            }
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .offset(slotOffset)
        .scaleEffect(isSelected && motionPolicy.permitsSpatialMotion ? 1.08 : 1.0)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func centerHub(activeItem: RadialMenuItem<ID>?) -> some View {
        let hubDiameter = max(24, metrics.innerRadius * 1.45)
        return ZStack {
            Circle()
                .fill(theme.colors.surface)
                .hairlineBorder(theme.colors.border, in: Circle())
            if let activeItem {
                Text(activeItem.title)
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors.primary)
                    .lineLimit(1)
                    .padding(.horizontal, theme.spacing.xxs)
            } else {
                Image(systemName: "circle.circle")
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.muted)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: hubDiameter, height: hubDiameter)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // --- [INTERACTION]

    private func handleDrag(_ transition: Drag.Transition, center: CGPoint) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                let stepped = RadialGeometry.step(radialState, pointer: sample.location, metrics: metrics)
                radialState = stepped.state
            case (.ended, let sample?):
                let stepped = RadialGeometry.step(radialState, pointer: sample.location, metrics: metrics)
                radialState = stepped.state
                switch stepped.outcome {
                    case .slot(let index, _):
                        if items.indices.contains(index), items[index].isEnabled {
                            onSelect(items[index])
                        } else {
                            onCancel()
                        }
                    case .resumeCurrent:
                        if !commitCurrentSelection() { onCancel() }
                    case .center, .cancelled:
                        onCancel()
                }
                radialState = RadialState(origin: center, slotCount: max(1, items.count))
            case (.cancelled, _):
                cancelSelection(center: center)
            case (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                break
        }
    }

    private func stepSelection(direction: MoveCommandDirection, center: CGPoint) {
        let enabledIndices = items.indices.filter { index in items[index].isEnabled }
        guard !enabledIndices.isEmpty else { return }
        let offset: Int =
            switch direction {
                case .right, .down: 1
                case .left, .up: -1
                @unknown default: 0
            }
        guard offset != 0,
            let nextSlot = RovingFocus.step(in: enabledIndices, current: radialState.currentSlot, offset: offset, boundary: .wrap)
        else { return }
        let angle = (360.0 / Double(max(1, items.count))) * Double(nextSlot)
        radialState = RadialState(
            origin: center,
            slotCount: max(1, items.count),
            lastAngleDegrees: angle,
            unwrappedAngleDegrees: angle,
            currentSlot: nextSlot,
            ringIndex: 0,
            maxVisitedRing: 0,
            cancelled: false,
        )
    }

    @discardableResult
    private func commitCurrentSelection() -> Bool {
        guard let slot = radialState.currentSlot, items.indices.contains(slot), items[slot].isEnabled else {
            return false
        }
        onSelect(items[slot])
        return true
    }

    private func cancelSelection(center: CGPoint) {
        radialState = RadialState(origin: center, slotCount: max(1, items.count))
        onCancel()
    }
}
