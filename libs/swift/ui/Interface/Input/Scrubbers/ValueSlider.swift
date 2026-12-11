internal import Appearance
public import CasePaths
public import Foundation
public import Interaction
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
        Group {
            switch mode {
                case .single(let binding, let enabledBounds):
                    singleBody(binding: binding, enabledBounds: enabledBounds)
                case .range(let binding):
                    rangeBody(binding: binding)
            }
        }
        .trackFocusModality()
    }

    // --- [SINGLE_SLIDER]

    private func singleBody(binding: Binding<Double>, enabledBounds: ClosedRange<Double>?) -> some View {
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

            if let bounds = scale.boundedRange {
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
            }
        }
    }

    // --- [RANGE_SLIDER]

    private func rangeBody(binding: Binding<ClosedRange<Double>>) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Text(title)
                    .font(theme.typography.callout)
                    .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                Spacer(minLength: theme.spacing.xs)
                Text("\(Text(binding.wrappedValue.lowerBound, format: format)) – \(Text(binding.wrappedValue.upperBound, format: format))", bundle: .module)
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
                if let unit { unit.font(theme.typography.caption).foregroundStyle(theme.colors.secondary) }
            }
            TrackSlider(mode: .range(binding), scale: scale, track: Capsule().fill(theme.colors.border), format: format, unit: unit, onEditingChanged: onEditingChanged)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }
}

struct SliderTrackGeometry {
    let width: CGFloat
    let thumbDiameter: CGFloat
    let layoutDirection: LayoutDirection

    var travel: CGFloat { max(0, width - thumbDiameter) }

    func position(at fraction: Double) -> CGFloat {
        let directed = layoutDirection == .rightToLeft ? 1 - fraction : fraction
        return min(width, thumbDiameter) / 2 + CGFloat(directed) * travel
    }

    func fraction(at position: CGFloat) -> Double {
        guard travel > 0 else { return 0 }
        let directed = min(max(Double((position - thumbDiameter / 2) / travel), 0), 1)
        return layoutDirection == .rightToLeft ? 1 - directed : directed
    }
}

struct TrackSlider<Track: View>: View {
    let mode: ValueSliderMode
    let scale: NumericScale
    var format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2))
    var unit: Text?
    var title: Text?
    var onEditingChanged: (@MainActor (Bool) -> Void)?
    let track: Track

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focusedHandle: RangeBoundHandle?
    @State private var active: (handle: RangeBoundHandle, origin: ClosedRange<Double>)?

    init(
        mode: ValueSliderMode,
        scale: NumericScale,
        track: Track,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)),
        unit: Text? = nil,
        title: Text? = nil,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) {
        self.mode = mode
        self.scale = scale
        self.format = format
        self.unit = unit
        self.title = title
        self.onEditingChanged = onEditingChanged
        self.track = track
    }

    private var bounds: ClosedRange<Double> {
        switch mode {
            case .single(let value, _):
                let clamped = scale.clamp(value.wrappedValue)
                return clamped...clamped
            case .range(let range): return range.wrappedValue
        }
    }

    private var handles: [RangeBoundHandle] {
        switch mode {
            case .single: [.lower]
            case .range: RangeBoundHandle.allCases
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let geometry = SliderTrackGeometry(width: proxy.size.width, thumbDiameter: 16, layoutDirection: layoutDirection)
            let lower = geometry.position(at: scale.fraction(bounds.lowerBound) ?? 0)
            let upper = geometry.position(at: scale.fraction(bounds.upperBound) ?? 1)
            ZStack {
                track
                    .frame(width: geometry.travel, height: 6)
                if case .range = mode {
                    Capsule()
                        .fill(isEnabled ? theme.colors.accent : theme.colors.disabled)
                        .frame(width: abs(upper - lower), height: 6)
                        .position(x: (lower + upper) / 2, y: proxy.size.height / 2)
                }
                ForEach(handles, id: \.self) { handle in
                    thumb(handle, diameter: geometry.thumbDiameter)
                        .position(x: handle == .lower ? lower : upper, y: proxy.size.height / 2)
                }
            }
            .contentShape(.rect)
            .pointerDrag(Drag.Configuration(minimumDistance: 0, axisLock: .horizontal, cancelsOnEscape: true), isEnabled: isEnabled) { transition in
                handleDrag(transition, geometry: geometry)
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .frame(height: 24)
    }

    private func thumb(_ handle: RangeBoundHandle, diameter: CGFloat) -> some View {
        let value = handle == .lower ? bounds.lowerBound : bounds.upperBound
        let label = title ?? Text(handle == .lower ? "Lower bound" : "Upper bound", bundle: .module)
        let borderColor = active?.handle == handle ? theme.colors.accent : theme.colors.border
        let formattedValue = Text(value, format: format)
        let valueLabel: Text = unit.map { Text("\(formattedValue) \($0)") } ?? formattedValue
        return Circle()
            .fill(theme.colors.canvas)
            .frame(width: diameter, height: diameter)
            .hairlineBorder(borderColor, in: Circle(), widthMultiplier: 1.5)
            .focusVisibleRing(isFocused: focusedHandle == handle, in: Circle())
            .shadow(radius: 1.5)
            .focusable(isEnabled)
            .focused($focusedHandle, equals: handle)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                guard isEnabled else { return .ignored }
                guard let delta = ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: .horizontal, layoutDirection: layoutDirection) else { return .ignored }
                change(handle, to: scale.advance(value, steps: delta.x))
                return .handled
            }
            .accessibilityLabel(label)
            .accessibilityValue(valueLabel)
            .accessibilityAdjustableAction { direction in
                adjust(handle, value: value, direction: direction)
            }
    }

    private func adjust(_ handle: RangeBoundHandle, value: Double, direction: AccessibilityAdjustmentDirection) {
        guard isEnabled else { return }
        switch direction {
            case .increment: change(handle, to: scale.advance(value, steps: 1))
            case .decrement: change(handle, to: scale.advance(value, steps: -1))
            @unknown default: break
        }
    }

    private func change(_ handle: RangeBoundHandle, to candidate: Double) {
        switch mode {
            case .single(let value, let enabled):
                let snapped = scale.snap(candidate)
                value.wrappedValue = enabled.map { allowed in min(max(snapped, allowed.lowerBound), allowed.upperBound) } ?? snapped
            case .range(let range):
                range.wrappedValue = RangeSliderMath.updatedRange(range.wrappedValue, moving: handle, to: candidate, scale: scale)
        }
    }

    private func handleDrag(_ transition: Drag.Transition, geometry: SliderTrackGeometry) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?), (.ended, let sample?):
                let fraction = geometry.fraction(at: sample.location.x)
                guard geometry.travel > 0, let candidate = scale.value(atFraction: fraction) else { return }
                let handle = active?.handle ?? (handles.count == 1 ? .lower : RangeSliderMath.nearestHandle(forFraction: fraction, in: bounds, scale: scale))
                if active == nil {
                    active = (handle, bounds)
                    focusedHandle = handle
                    onEditingChanged?(true)
                }
                change(handle, to: candidate)
                if transition.phase == .ended, active.take() != nil { onEditingChanged?(false) }
            case (.ended, nil):
                if active.take() != nil { onEditingChanged?(false) }
            case (.cancelled, _): cancel()
            case (.idle, _), (.pending, _), (.active, nil): break
        }
    }

    private func cancel() {
        guard let origin = active.take()?.origin else { return }
        switch mode {
            case .single(let value, _): value.wrappedValue = origin.lowerBound
            case .range(let value): value.wrappedValue = origin
        }
        onEditingChanged?(false)
    }
}
