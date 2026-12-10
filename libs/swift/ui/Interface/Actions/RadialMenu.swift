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
    private let onSelect: @MainActor (RadialMenuItem<ID>, Int) -> Void
    private let onCancel: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled

    @State private var radialState: RadialState
    @State private var isDragging = false
    @FocusState private var isFocused: Bool

    public init(
        items: [RadialMenuItem<ID>],
        metrics: RadialMetrics = .standard,
        onSelect: @escaping @MainActor (RadialMenuItem<ID>, Int) -> Void,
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
        let activeIndex = radialState.currentSlot.flatMap { slot in isEnabled && items.indices.contains(slot) && items[slot].isEnabled ? slot : nil }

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
        .contentShape(Circle())
        .pointerDrag(
            Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true),
            isEnabled: isEnabled && !items.isEmpty,
        ) { transition in
            handleDrag(transition, center: center)
        }
        .focusable(isEnabled && !items.isEmpty)
        .focused($isFocused)
        .focusEffectDisabled()
        .focusVisibleRing(isFocused: isFocused, in: Circle())
        .onMoveCommand { direction in
            stepSelection(direction: direction, center: center)
        }
        .onKeyPress(.return) {
            !isDragging && commitCurrentSelection() ? .handled : .ignored
        }
        .onKeyPress(.escape) {
            guard !isDragging else { return .ignored }
            cancelSelection(center: center)
            return .handled
        }
        .onChange(of: items.map(\.id)) {
            radialState = RadialState(origin: center, slotCount: max(1, items.count))
        }
        .onChange(of: metrics) {
            radialState = RadialState(origin: center, slotCount: max(1, items.count))
        }
        .accessibilityElement(children: .contain)
        .trackFocusModality()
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
        let foreground: SwiftUI.Color =
            if isSelected {
                SwiftUI.Color(theme.colors.foreground(theme.colors.primary, on: activeFill))
            } else {
                (isEnabled && item.isEnabled ? theme.colors.primary : theme.colors.disabled).swiftUIColor
            }
        return VStack(spacing: theme.spacing.xxs) {
            if let systemImage = item.systemImage {
                Image(systemName: systemImage)
                    .font(theme.typography.headline)
                    .accessibilityHidden(true)
            }
            Text(item.title)
                .font(theme.typography.caption)
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, theme.spacing.xs)
        .padding(.vertical, theme.spacing.xxs)
        .background {
            Capsule().fill(isSelected ? activeFill.swiftUIColor : .clear)
        }
        .accessibilityRepresentation {
            Button(role: item.role) {
                _ = selectSlot(index, ring: 0)
            } label: {
                Text(item.title)
            }
            .disabled(!isEnabled || !item.isEnabled)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .offset(slotOffset)
        .scaleEffect(isSelected && motionPolicy.permitsSpatialMotion ? 1.08 : 1.0)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: isSelected)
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
            case (.active, let sample?), (.ended, let sample?):
                let initial = isDragging ? radialState : RadialState(origin: center, slotCount: max(1, items.count))
                let stepped = RadialGeometry.step(initial, pointer: sample.location, metrics: metrics)
                radialState = stepped.state
                isDragging = transition.phase == .active
                guard !isDragging else { return }
                let committed =
                    switch stepped.outcome {
                        case .slot(let index, let ring): selectSlot(index, ring: ring)
                        case .resumeCurrent: commitCurrentSelection()
                        case .center, .cancelled: false
                    }
                if !committed { onCancel() }
                radialState = RadialState(origin: center, slotCount: max(1, items.count))
            case (.cancelled, _):
                cancelSelection(center: center)
            case (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                break
        }
    }

    private func stepSelection(direction: MoveCommandDirection, center: CGPoint) {
        guard isEnabled, !isDragging else { return }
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
        )
    }

    @discardableResult
    private func commitCurrentSelection() -> Bool {
        radialState.currentSlot.map { selectSlot($0, ring: radialState.ringIndex) } ?? false
    }

    private func selectSlot(_ slot: Int, ring: Int) -> Bool {
        guard isEnabled, items.indices.contains(slot), items[slot].isEnabled else { return false }
        onSelect(items[slot], ring)
        return true
    }

    private func cancelSelection(center: CGPoint) {
        isDragging = false
        radialState = RadialState(origin: center, slotCount: max(1, items.count))
        onCancel()
    }
}
