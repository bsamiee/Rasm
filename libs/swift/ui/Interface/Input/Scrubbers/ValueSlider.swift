internal import Appearance
public import CasePaths
public import Foundation
public import Interaction
internal import Motion
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum ValueSliderMode: ~Sendable {
    case single(Binding<Double>, enabledBounds: ClosedRange<Double>? = nil)
    case range(Binding<ClosedRange<Double>>)
}

public enum RangeBoundHandle: Hashable, CaseIterable, Sendable {
    case lower
    case upper
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RangeSliderMath: Sendable {
    public static func updatedRange(
        _ current: ClosedRange<Double>,
        moving handle: RangeBoundHandle,
        to candidate: Double,
        scale: NumericScale,
    ) -> ClosedRange<Double> {
        let snapped = scale.snap(candidate)
        return switch handle {
            case .lower:
                min(snapped, current.upperBound)...current.upperBound
            case .upper:
                current.lowerBound...max(snapped, current.lowerBound)
        }
    }

    public static func nearestHandle(
        forFraction fraction: Double,
        in current: ClosedRange<Double>,
        scale: NumericScale,
    ) -> RangeBoundHandle {
        let lowerFraction = scale.fraction(current.lowerBound) ?? 0
        let upperFraction = scale.fraction(current.upperBound) ?? 1
        return abs(fraction - lowerFraction) <= abs(fraction - upperFraction) ? .lower : .upper
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ValueSlider: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    private let mode: ValueSliderMode
    private let scale: NumericScale
    private let format: FloatingPointFormatStyle<Double>
    private let unit: Text?
    private let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var trackWidth: CGFloat = 200
    @State private var activeHandle: RangeBoundHandle?
    @State private var dragOriginRange: ClosedRange<Double>?

    public init(
        _ title: LocalizedStringResource,
        value: Binding<Double>,
        scale: NumericScale,
        enabledBounds: ClosedRange<Double>? = nil,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)),
        unit: Text? = nil,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) {
        self.title = title
        mode = .single(value, enabledBounds: enabledBounds)
        self.scale = scale
        self.format = format
        self.unit = unit
        self.onEditingChanged = onEditingChanged
    }

    public init(
        _ title: LocalizedStringResource,
        range: Binding<ClosedRange<Double>>,
        scale: NumericScale,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)),
        unit: Text? = nil,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) {
        self.title = title
        mode = .range(range)
        self.scale = scale
        self.format = format
        self.unit = unit
        self.onEditingChanged = onEditingChanged
    }

    // --- [BODY]

    public var body: some View {
        switch mode {
            case .single(let binding, let enabledBounds):
                singleBody(binding: binding, enabledBounds: enabledBounds)
            case .range(let binding):
                rangeBody(binding: binding)
        }
    }

    // --- [SINGLE_SLIDER]

    private func singleBody(binding: Binding<Double>, enabledBounds: ClosedRange<Double>?) -> some View {
        let bounds = scale.boundedRange ?? 0...1
        let clampedBinding = Binding<Double>(
            get: { scale.clamp(binding.wrappedValue) },
            set: { updated in
                let snapped = scale.snap(updated)
                binding.wrappedValue = enabledBounds.map { allowed in min(max(snapped, allowed.lowerBound), allowed.upperBound) } ?? snapped
            },
        )
        let ticks = scale.displayTicks

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Text(title)
                    .font(theme.typography.callout)
                    .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                    .valueScrubbing(clampedBinding, scale: scale, axis: .horizontal, onEditingChanged: onEditingChanged)

                Spacer(minLength: theme.spacing.xs)

                FieldControl(
                    title,
                    value: clampedBinding,
                    scale: scale,
                    format: format,
                    unit: unit,
                    allowsScrubbing: true,
                    chrome: .inset,
                )
                .frame(width: 84)
            }

            if !ticks.isEmpty {
                Slider(
                    value: clampedBinding,
                    in: bounds,
                    neutralValue: scale.neutralDetent?.value,
                    enabledBounds: enabledBounds,
                    label: { Text(title) },
                    ticks: {
                        SliderTickContentForEach(ticks, id: \.self) { tickValue in
                            SliderTick(tickValue)
                        }
                    },
                    onEditingChanged: { editing in onEditingChanged?(editing) },
                )
                .labelsHidden()
            } else {
                Slider(
                    value: clampedBinding,
                    in: bounds,
                    neutralValue: scale.neutralDetent?.value,
                    enabledBounds: enabledBounds,
                    label: { Text(title) },
                    onEditingChanged: { editing in onEditingChanged?(editing) },
                )
                .labelsHidden()
            }
        }
    }

    // --- [RANGE_SLIDER]

    private func rangeBody(binding: Binding<ClosedRange<Double>>) -> some View {
        let lowerFraction = scale.fraction(binding.wrappedValue.lowerBound) ?? 0
        let upperFraction = scale.fraction(binding.wrappedValue.upperBound) ?? 1
        let isRTL = layoutDirection == .rightToLeft
        let visualStart = isRTL ? 1 - upperFraction : lowerFraction
        let visualEnd = isRTL ? 1 - lowerFraction : upperFraction
        let spanWidth = max(0, CGFloat(visualEnd - visualStart) * trackWidth)
        let startX = CGFloat(visualStart) * trackWidth

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Text(title)
                    .font(theme.typography.callout)
                    .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)

                Spacer(minLength: theme.spacing.xs)

                Text(verbatim: "\(binding.wrappedValue.lowerBound.formatted(format)) – \(binding.wrappedValue.upperBound.formatted(format))")
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
            }

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.colors.border)
                    .frame(height: 4)

                Capsule()
                    .fill(isEnabled ? theme.colors.accent : theme.colors.disabled)
                    .frame(width: spanWidth, height: 4)
                    .offset(x: startX)

                rangeThumb(handle: .lower, fraction: isRTL ? 1 - lowerFraction : lowerFraction, binding: binding)
                rangeThumb(handle: .upper, fraction: isRTL ? 1 - upperFraction : upperFraction, binding: binding)
            }
            .frame(height: 24)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                if width > 0 { trackWidth = width }
            }
            .pointerDrag(
                Drag.Configuration(minimumDistance: 0, axisLock: .horizontal, cancelsOnEscape: true),
                isEnabled: isEnabled,
            ) { transition in
                handleRangeDrag(transition: transition, binding: binding)
            }
            .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: activeHandle)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private func rangeThumb(
        handle: RangeBoundHandle,
        fraction: Double,
        binding: Binding<ClosedRange<Double>>,
    ) -> some View {
        let (value, label): (Double, Text) =
            switch handle {
                case .lower: (binding.wrappedValue.lowerBound, Text("Lower bound", bundle: .module))
                case .upper: (binding.wrappedValue.upperBound, Text("Upper bound", bundle: .module))
            }
        let xPosition = CGFloat(min(max(fraction, 0), 1)) * max(1, trackWidth - 16) + 8

        return Circle()
            .fill(theme.colors.canvas)
            .frame(width: 16, height: 16)
            .hairlineBorder(
                activeHandle == handle ? theme.colors.accent : theme.colors.border,
                in: Circle(),
                widthMultiplier: activeHandle == handle ? 2 : 1.5,
            )
            .shadow(radius: 1.5)
            .position(x: xPosition, y: 12)
            .focusable(isEnabled)
            .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                guard isEnabled else { return .ignored }
                let multiplier = ScrubPrecision(modifiers: press.modifiers).multiplier
                let sign = ValueScrubbingMath.directionalSign(axis: .horizontal, layoutDirection: layoutDirection)
                let step = (press.key == .rightArrow ? 1.0 : -1.0) * sign
                let next = scale.advance(value, steps: step, scaleMultiplier: multiplier)
                binding.wrappedValue = RangeSliderMath.updatedRange(binding.wrappedValue, moving: handle, to: next, scale: scale)
                return .handled
            }
            .accessibilityLabel(label)
            .accessibilityValue(Text(value, format: format))
            .accessibilityAdjustableAction { direction in
                guard isEnabled else { return }
                let step: Double =
                    switch direction {
                        case .increment: 1
                        case .decrement: -1
                        @unknown default: 0
                    }
                if step != 0 {
                    let next = scale.advance(value, steps: step)
                    binding.wrappedValue = RangeSliderMath.updatedRange(binding.wrappedValue, moving: handle, to: next, scale: scale)
                }
            }
    }

    private func handleRangeDrag(transition: Drag.Transition, binding: Binding<ClosedRange<Double>>) {
        guard trackWidth > 0 else { return }
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                let rawFraction = min(max(Double(sample.location.x / trackWidth), 0), 1)
                let logicalFraction = layoutDirection == .rightToLeft ? 1 - rawFraction : rawFraction
                let targetHandle: RangeBoundHandle =
                    activeHandle
                    ?? {
                        let chosen = RangeSliderMath.nearestHandle(forFraction: logicalFraction, in: binding.wrappedValue, scale: scale)
                        activeHandle = chosen
                        dragOriginRange = binding.wrappedValue
                        onEditingChanged?(true)
                        return chosen
                    }()
                if let candidate = scale.value(atFraction: logicalFraction) {
                    binding.wrappedValue = RangeSliderMath.updatedRange(binding.wrappedValue, moving: targetHandle, to: candidate, scale: scale)
                }
            case (.ended, _):
                if activeHandle != nil {
                    activeHandle = nil
                    dragOriginRange = nil
                    onEditingChanged?(false)
                }
            case (.cancelled, _):
                if let origin = dragOriginRange.take() {
                    binding.wrappedValue = origin
                }
                if activeHandle != nil {
                    activeHandle = nil
                    onEditingChanged?(false)
                }
            case (.idle, _), (.pending, _), (.active, nil):
                break
        }
    }
}
