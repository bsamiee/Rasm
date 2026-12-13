public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum ValueSliderMode: ~Sendable {
    case single(Binding<Double>, enabledBounds: ClosedRange<Double>? = nil)
    case range(Binding<ClosedRange<Double>>, minimumSpan: Double = 0)
}

enum RangeBoundHandle: Hashable, CaseIterable, Sendable {
    case lower
    case upper

    var title: LocalizedStringResource {
        switch self {
        case .lower: LocalizedStringResource("Lower bound", bundle: .module)
        case .upper: LocalizedStringResource("Upper bound", bundle: .module)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ValueSliderMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var minimumTickSpacing: CGFloat?
    public var thumbDiameter: CGFloat?
    public var trackThickness: CGFloat?
    public var trackPadding: CGFloat?
    public var verticalMinimumLength: CGFloat?
    public var controlSpacing: CGFloat?

    public init(
        minimumTickSpacing: CGFloat? = nil, thumbDiameter: CGFloat? = nil, trackThickness: CGFloat? = nil, trackPadding: CGFloat? = nil, verticalMinimumLength: CGFloat? = nil,
        controlSpacing: CGFloat? = nil
    ) {
        self.minimumTickSpacing = minimumTickSpacing.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.thumbDiameter = thumbDiameter.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.trackThickness = trackThickness.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.trackPadding = trackPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.verticalMinimumLength = verticalMinimumLength.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.controlSpacing = controlSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var valueSliderMetrics = ValueSliderMetrics.standard }

extension View { public func valueSliderMetrics(_ metrics: ValueSliderMetrics) -> some View { environment(\.valueSliderMetrics, metrics) } }

enum RangeSliderMath: Sendable {
    static func limits(_ current: ClosedRange<Double>, moving handle: RangeBoundHandle, scale: NumericScale, minimumSpan: Double) -> ClosedRange<Double> {
        let span = min(minimumSpan.isNaN ? 0 : max(0, minimumSpan), scale.span ?? .greatestFiniteMagnitude)
        switch handle {
        case .lower:
            let upper = scale.clamp(current.upperBound)
            let edge = upper - span
            let limit = upper - edge >= span ? edge : edge.nextDown
            return -.infinity...limit
        case .upper:
            let lower = scale.clamp(current.lowerBound)
            let edge = lower + span
            let limit = edge - lower >= span ? edge : edge.nextUp
            return limit...Double.infinity
        }
    }

    static func updatedRange(
        _ current: ClosedRange<Double>, moving handle: RangeBoundHandle, to candidate: Double, scale: NumericScale, minimumSpan: Double, snapping: Bool = true
    ) -> ClosedRange<Double> {
        let limits = limits(current, moving: handle, scale: scale, minimumSpan: minimumSpan)
        let original = handle == .lower ? current.lowerBound : current.upperBound
        let sign: FloatingPointSign = candidate < original ? .minus : .plus
        return scale.project(candidate, within: limits, moving: sign, snapping: snapping).map { selected in
            switch handle {
            case .lower: selected...scale.clamp(current.upperBound)
            case .upper: scale.clamp(current.lowerBound)...selected
            }
        } ?? current
    }

    static func nearestHandle(forFraction fraction: Double, in current: ClosedRange<Double>, scale: NumericScale) -> RangeBoundHandle {
        let lowerFraction = scale.fraction(current.lowerBound) ?? 0
        let upperFraction = scale.fraction(current.upperBound) ?? 1
        let distances = (abs(fraction - lowerFraction), abs(fraction - upperFraction))
        return distances.0 == distances.1 ? (fraction <= lowerFraction ? .lower : .upper) : (distances.0 < distances.1 ? .lower : .upper)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ValueSlider: View {
    // --- [STATE]

    private enum EditingSource: Hashable {
        case scrub
        case field
        case endpoint(RangeBoundHandle)
        case track
    }

    private let title: LocalizedStringResource
    private let mode: ValueSliderMode
    private let scale: NumericScale
    private let format: FloatingPointFormatStyle<Double>
    private let unit: Text?
    private let onEditingChanged: (@MainActor (Bool) -> Void)?
    private let trackAxis: Axis
    private let reversesTrack: Bool

    @Environment(\.theme) private var theme
    @Environment(\.valueSliderMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.formFieldEvents) private var fieldEvents
    @State private var fieldFocused = false
    @State private var editing: Set<EditingSource> = []
    @State private var tickCapacity = 0

    public init(
        _ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale, enabledBounds: ClosedRange<Double>? = nil,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)), unit: Text? = nil, onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.title = title
        mode = .single(value, enabledBounds: enabledBounds)
        self.scale = scale
        self.format = format
        self.unit = unit
        self.onEditingChanged = onEditingChanged
        trackAxis = .horizontal
        reversesTrack = false
    }

    public init(
        _ title: LocalizedStringResource, range: Binding<ClosedRange<Double>>, scale: NumericScale, minimumSpan: Double = 0, axis: Axis = .horizontal, reversed: Bool = false,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)), unit: Text? = nil, onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.title = title
        mode = .range(range, minimumSpan: minimumSpan)
        self.scale = scale
        self.format = format
        self.unit = unit
        self.onEditingChanged = onEditingChanged
        trackAxis = axis
        reversesTrack = reversed
    }

    // --- [BODY]

    public var body: some View {
        Group {
            switch mode {
            case .single(let binding, let enabledBounds): singleBody(binding: binding, enabledBounds: enabledBounds)
            case .range(let binding, let minimumSpan): rangeBody(binding: binding, minimumSpan: minimumSpan)
            }
        }.onDisappear {
            let wasEditing = !editing.isEmpty
            editing = []
            (wasEditing ? onEditingChanged : nil)?(false)
        }
    }

    // --- [SINGLE_SLIDER]

    private func singleBody(binding: Binding<Double>, enabledBounds: ClosedRange<Double>?) -> some View {
        let direct = binding.trackingEdits(fieldEvents)
        let admitted = scale.restricted(to: enabledBounds)
        let input = admitted ?? scale
        let canEdit = isEnabled && admitted != nil
        let displayed = input.clamp(binding.wrappedValue)
        let currentValue = formatted(displayed, on: input)
        let tickSpacing = metrics.minimumTickSpacing ?? theme.spacing.lg
        let spacing = metrics.controlSpacing ?? theme.spacing.xs

        return VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: spacing) {
                Text(title).font(theme.typography.callout).foregroundStyle(canEdit ? theme.colors.primary : theme.colors.disabled).valueScrubbing(direct, scale: input) { editing in
                    editingChanged(editing, from: .scrub)
                }.accessibilityHidden(true)

                Spacer(minLength: spacing)

                FieldControl(
                    title, mode: .numeric(binding, scale: input, format: format, unit: unit, scrubbing: nil, onEditingChanged: { editingChanged($0, from: .field) }), chrome: .inset,
                    focus: $fieldFocused)
            }

            scale.boundedRange.map { bounds in
                let trackValue = Binding(
                    get: { input.clamp(binding.wrappedValue) },
                    set: { candidate, transaction in
                        let current = binding.wrappedValue
                        switch admitted?.project(candidate, within: nil, moving: candidate < current ? .minus : .plus) {
                        case let next? where next.bitPattern != current.bitPattern: direct.transaction(transaction).wrappedValue = next
                        case .some, nil: ()
                        }
                    })
                return Slider(
                    value: trackValue, in: bounds, neutralValue: scale.neutralDetent?.value, enabledBounds: enabledBounds.flatMap { _ in admitted?.boundedRange }, label: { Text(title) },
                    currentValueLabel: { currentValue }, ticks: { SliderTickContentForEach(scale.ticks(fitting: tickCapacity), id: \.self) { SliderTick($0) } },
                    onEditingChanged: { editingChanged($0, from: .track) }
                ).labelsHidden().onGeometryChange(for: Int.self) { proxy in
                    Int(exactly: (proxy.size.width / max(tickSpacing, 1)).rounded(.down)) ?? 0
                } action: { capacity in
                    tickCapacity = capacity
                }.onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end], phases: [.down, .repeat]) { press in
                    switch (canEdit, press.key, press.modifiers.isDisjoint(with: [.command, .control])) {
                    case (true, .home, true), (true, .end, true):
                        let increasing = press.key == .end
                        let candidate = increasing ? input.boundedRange?.upperBound : input.boundedRange?.lowerBound
                        switch candidate.flatMap({ input.project($0, within: nil, moving: increasing ? .plus : .minus) }) {
                        case let target?: adjustTrack(direct, to: target)
                        case nil: ()
                        }
                        return .handled
                    case (true, _, _):
                        switch ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) {
                        case let movement?:
                            adjustTrack(direct, to: input.advance(binding.wrappedValue, steps: 1, scaleMultiplier: movement.x + movement.y))
                            return .handled
                        case nil: return .ignored
                        }
                    case (false, _, _): return .ignored
                    }
                }.accessibilityAdjustableAction { direction in
                    switch (canEdit, direction) {
                    case (true, .increment): adjustTrack(direct, to: input.advance(binding.wrappedValue, steps: 1))
                    case (true, .decrement): adjustTrack(direct, to: input.advance(binding.wrappedValue, steps: -1))
                    default: ()
                    }
                }.accessibilityValue(currentValue)
            }
        }.disabled(!canEdit).onChange(of: canEdit) { _, editable in (editable ? nil : editingChanged)?(false, .track) }
    }

    // --- [RANGE_SLIDER]

    private func rangeBody(binding: Binding<ClosedRange<Double>>, minimumSpan: Double) -> some View {
        let lower = Text(verbatim: scale.formatted(binding.wrappedValue.lowerBound, as: format))
        let upper = Text(verbatim: scale.formatted(binding.wrappedValue.upperBound, as: format))
        let spacing = metrics.controlSpacing ?? theme.spacing.xs
        return VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: spacing) {
                Text(title).font(theme.typography.callout).foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                Spacer(minLength: spacing)
                Text("\(lower) – \(upper)", bundle: .module).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary)
                unit.map { unit in unit.font(theme.typography.caption).foregroundStyle(theme.colors.secondary) }
            }.accessibilityHidden(true)
            switch scale.boundedRange {
            case .some:
                TrackSlider(
                    mode: .range(binding.trackingEdits(fieldEvents), minimumSpan: minimumSpan), scale: scale, track: Capsule().fill(theme.colors.border), format: format, unit: unit, axis: trackAxis,
                    reversed: reversesTrack, onEditingChanged: { editingChanged($0, from: .track) })
            case nil:
                ForEach(RangeBoundHandle.allCases, id: \.self) { handle in
                    let limits = RangeSliderMath.limits(binding.wrappedValue, moving: handle, scale: scale, minimumSpan: minimumSpan)
                    let input = scale.restricted(to: limits)
                    let endpoint = Binding(
                        get: { handle == .lower ? binding.wrappedValue.lowerBound : binding.wrappedValue.upperBound },
                        set: { proposed, transaction in
                            let current = binding.wrappedValue
                            let next = RangeSliderMath.updatedRange(current, moving: handle, to: proposed, scale: scale, minimumSpan: minimumSpan, snapping: false)
                            switch next == current ? nil : next {
                            case let updated?: binding.transaction(transaction).wrappedValue = updated
                            case nil: ()
                            }
                        })
                    FieldControl(
                        handle.title, mode: .numeric(endpoint, scale: input ?? scale, format: format, unit: unit, onEditingChanged: { editingChanged($0, from: .endpoint(handle)) }), chrome: .inset
                    ).disabled(input == nil)
                }
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    // --- [EDITS]

    private func editingChanged(_ began: Bool, from source: EditingSource) {
        let wasEditing = !editing.isEmpty
        editing = began ? editing.union([source]) : editing.subtracting([source])
        (began && source != .field && fieldFocused ? $fieldFocused : nil)?.wrappedValue = false
        (wasEditing == editing.isEmpty ? onEditingChanged : nil)?(!editing.isEmpty)
    }

    private func adjustTrack(_ value: Binding<Double>, to next: Double) {
        switch (next.bitPattern == value.wrappedValue.bitPattern, editing.contains(.track)) {
        case (true, _): ()
        case (false, true): value.wrappedValue = next
        case (false, false):
            editingChanged(true, from: .track)
            value.wrappedValue = next
            editingChanged(false, from: .track)
        }
    }

    private func formatted(_ value: Double, on scale: NumericScale) -> Text {
        let text = Text(verbatim: scale.formatted(value, as: format))
        return unit.map { Text("\(text) \($0)", bundle: .module) } ?? text
    }
}

struct SliderTrackGeometry {
    let width: CGFloat
    let thumbDiameter: CGFloat
    let layoutDirection: LayoutDirection
    var isReversed = false

    var travel: CGFloat { max(0, width - thumbDiameter) }

    func position(at fraction: Double) -> CGFloat {
        let directed = isMirrored ? 1 - fraction : fraction
        return min(width, thumbDiameter) / 2 + CGFloat(directed) * travel
    }

    func fraction(at position: CGFloat) -> Double {
        let directed = travel > 0 ? min(max(Double((position - thumbDiameter / 2) / travel), 0), 1) : 0.5
        return isMirrored ? 1 - directed : directed
    }

    private var isMirrored: Bool { isReversed != (layoutDirection == .rightToLeft) }
}

struct TrackSlider<Track: View>: View {
    let mode: ValueSliderMode
    let scale: NumericScale
    var format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2))
    var unit: Text?
    var title: Text?
    var axis: Axis
    var reversed: Bool
    var onEditingChanged: (@MainActor (Bool) -> Void)?
    let track: Track

    @Environment(\.theme) private var theme
    @Environment(\.valueSliderMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @FocusState private var focusedHandle: RangeBoundHandle?
    @State private var active: Edit?

    private struct Values: Equatable {
        let lower: Double
        let upper: Double

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.lower.bitPattern == rhs.lower.bitPattern && lhs.upper.bitPattern == rhs.upper.bitPattern }
    }

    private struct Edit {
        var handle: RangeBoundHandle
        let origin: Values
        var expected: Values
        let start: CGFloat
        let grabOffset: CGFloat?
        var overlaps: Bool
    }

    init(
        mode: ValueSliderMode, scale: NumericScale, track: Track, format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)), unit: Text? = nil, title: Text? = nil,
        axis: Axis = .horizontal, reversed: Bool = false, onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.mode = mode
        self.scale = scale
        self.format = format
        self.unit = unit
        self.title = title
        self.axis = axis
        self.reversed = reversed
        self.onEditingChanged = onEditingChanged
        self.track = track
    }

    private var values: Values {
        switch mode {
        case .single(let value, _): .init(lower: value.wrappedValue, upper: value.wrappedValue)
        case .range(let value, _): .init(lower: value.wrappedValue.lowerBound, upper: value.wrappedValue.upperBound)
        }
    }

    private var bounds: ClosedRange<Double> {
        switch mode {
        case .single(let value, let enabled):
            let clamped = scale.project(value.wrappedValue, within: enabled, snapping: false) ?? scale.clamp(value.wrappedValue)
            return clamped...clamped
        case .range(let range, _): return scale.clamp(range.wrappedValue.lowerBound)...scale.clamp(range.wrappedValue.upperBound)
        }
    }

    private var handles: [RangeBoundHandle] {
        switch mode {
        case .single: [.lower]
        case .range: RangeBoundHandle.allCases
        }
    }

    var body: some View {
        let horizontal = axis == .horizontal
        let diameter = metrics.thumbDiameter ?? max(theme.spacing.lg, theme.radii.control * 2)
        let trackBreadth = max(pixelLength, metrics.trackThickness ?? theme.spacing.xs)
        let padding = metrics.trackPadding ?? theme.spacing.xs
        let height = diameter + 2 * padding
        let verticalMinimum = metrics.verticalMinimumLength ?? (diameter + theme.spacing.xxl)
        return GeometryReader { proxy in
            let length = horizontal ? proxy.size.width : proxy.size.height
            let center = (horizontal ? proxy.size.height : proxy.size.width) / 2
            let geometry = SliderTrackGeometry(width: length, thumbDiameter: diameter, layoutDirection: horizontal ? layoutDirection : .leftToRight, isReversed: horizontal ? reversed : !reversed)
            let lower = geometry.position(at: scale.fraction(bounds.lowerBound) ?? 0)
            let upper = geometry.position(at: scale.fraction(bounds.upperBound) ?? 1)
            ZStack {
                track.frame(width: horizontal ? geometry.travel : trackBreadth, height: horizontal ? trackBreadth : geometry.travel)
                switch mode {
                case .range:
                    let midpoint = (lower + upper) / 2
                    let selected = abs(upper - lower)
                    Capsule().fill(isEnabled ? theme.colors.accent : theme.colors.disabled).frame(width: horizontal ? selected : trackBreadth, height: horizontal ? trackBreadth : selected).position(
                        x: horizontal ? midpoint : center, y: horizontal ? center : midpoint)
                case .single: EmptyView()
                }
                ForEach(handles, id: \.self) { handle in
                    let position = handle == .lower ? lower : upper
                    thumb(handle, diameter: diameter).position(x: horizontal ? position : center, y: horizontal ? center : position).zIndex(focusedHandle == handle ? 1 : 0)
                }
            }.contentShape(.rect).pointerDrag(Drag.Configuration(minimumDistance: 0, axisLock: horizontal ? .horizontal : .vertical), isEnabled: isEnabled) { transition in
                handleDrag(transition, geometry: geometry)
            }.environment(\.layoutDirection, .leftToRight)
        }.frame(minWidth: horizontal ? height : nil, maxWidth: horizontal ? .infinity : height, minHeight: horizontal ? height : verticalMinimum, maxHeight: horizontal ? height : .infinity)
            .onDisappear { finishDrag(reverting: true) }
    }

    private func thumb(_ handle: RangeBoundHandle, diameter: CGFloat) -> some View {
        let value = handle == .lower ? bounds.lowerBound : bounds.upperBound
        let label = title ?? Text(handle.title)
        let borderColor = active?.handle == handle ? theme.colors.accent : theme.colors.border
        let formattedValue = Text(verbatim: scale.formatted(value, as: format))
        let valueLabel = unit.map { Text("\(formattedValue) \($0)", bundle: .module) } ?? formattedValue
        let sensitivity: Axis.Set = axis == .horizontal ? .horizontal : .vertical
        return Circle().fill(theme.colors[isEnabled ? .canvas : .surface]).frame(width: diameter, height: diameter).hairlineBorder(borderColor, in: Circle()).focusVisibleRing(
            isFocused: focusedHandle == handle, in: Circle()
        ).focusable(isEnabled).focused($focusedHandle, equals: handle).focusEffectDisabled().onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end], phases: [.down, .repeat]) {
            press in
            switch (isEnabled, active == nil, press.key, press.modifiers.isDisjoint(with: [.command, .control])) {
            case (true, true, .home, true), (true, true, .end, true):
                let limits = inputScale(for: handle)?.boundedRange
                let bound = press.key == .home ? limits?.lowerBound : limits?.upperBound
                switch bound {
                case let target?: edit(handle, to: target)
                case nil: ()
                }
                return .handled
            case (true, true, _, _):
                switch ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: sensitivity, layoutDirection: layoutDirection) {
                case let delta?:
                    adjust(handle, by: (delta.x + delta.y) * (reversed ? -1 : 1))
                    return .handled
                case nil: return .ignored
                }
            default: return .ignored
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(valueLabel).accessibilityRespondsToUserInteraction(isEnabled).accessibilityAdjustableAction {
            direction in
            switch (isEnabled, active == nil, direction) {
            case (true, true, .increment): adjust(handle, by: 1)
            case (true, true, .decrement): adjust(handle, by: -1)
            default: ()
            }
        }
    }

    private func inputScale(for handle: RangeBoundHandle) -> NumericScale? {
        switch mode {
        case .single(_, let limits): scale.restricted(to: limits)
        case .range(let value, let minimumSpan): scale.restricted(to: RangeSliderMath.limits(value.wrappedValue, moving: handle, scale: scale, minimumSpan: minimumSpan))
        }
    }

    private func adjust(_ handle: RangeBoundHandle, by offset: Double) {
        let value = handle == .lower ? bounds.lowerBound : bounds.upperBound
        switch inputScale(for: handle) {
        case let input?: edit(handle, to: input.advance(value, steps: 1, scaleMultiplier: offset), snapping: false)
        case nil: ()
        }
    }

    private func edit(_ handle: RangeBoundHandle, to candidate: Double, snapping: Bool = true) {
        switch mode {
        case .single(let value, let enabled):
            let current = value.wrappedValue
            let sign: FloatingPointSign = candidate < current ? .minus : .plus
            switch scale.project(candidate, within: enabled, moving: sign, snapping: snapping) {
            case let next? where next.bitPattern != current.bitPattern: performEdit { value.wrappedValue = next }
            case .some, nil: ()
            }
        case .range(let range, let minimumSpan):
            let current = range.wrappedValue
            let updated = RangeSliderMath.updatedRange(current, moving: handle, to: candidate, scale: scale, minimumSpan: minimumSpan, snapping: snapping)
            switch updated == current ? nil : updated {
            case let next?: performEdit { range.wrappedValue = next }
            case nil: ()
            }
        }
    }

    private func performEdit(_ commit: () -> Void) {
        let notify = active == nil ? onEditingChanged : nil
        notify?(true)
        commit()
        notify?(false)
    }

    private func handleDrag(_ transition: Drag.Transition, geometry: SliderTrackGeometry) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?) where isEnabled, (.ended, let sample?) where isEnabled:
            let start = axis == .horizontal ? sample.startLocation.x : sample.startLocation.y
            let position = axis == .horizontal ? sample.location.x : sample.location.y
            switch (active, isEnabled && geometry.travel > 0, transition.phase) {
            case (nil, true, .active):
                let fraction = geometry.fraction(at: start)
                let handle = handles.count == 1 ? .lower : RangeSliderMath.nearestHandle(forFraction: fraction, in: bounds, scale: scale)
                let value = handle == .lower ? bounds.lowerBound : bounds.upperBound
                let offset = scale.fraction(value).map { start - geometry.position(at: $0) }.flatMap { abs($0) <= geometry.thumbDiameter / 2 ? $0 : nil }
                let overlaps = handles.count > 1 && bounds.lowerBound == bounds.upperBound && offset != nil
                let selected = overlaps ? focusedHandle ?? handle : handle
                focusedHandle = selected
                onEditingChanged?(true)
                let origin = values
                active = .init(handle: selected, origin: origin, expected: origin, start: start, grabOffset: offset, overlaps: overlaps)
            default: ()
            }
            switch active {
            case let state? where state.expected == values && geometry.travel > 0 && (state.grabOffset == nil || position != state.start):
                let fraction = geometry.fraction(at: position - (state.grabOffset ?? 0))
                let handle = state.overlaps ? (fraction < (scale.fraction(bounds.lowerBound) ?? 0) ? RangeBoundHandle.lower : .upper) : state.handle
                focusedHandle = handle
                active?.handle = handle
                active?.overlaps = false
                switch scale.value(atFraction: fraction) {
                case let candidate?: edit(handle, to: candidate, snapping: ScrubPrecision(modifiers: sample.modifiers) != .fine)
                case nil: ()
                }
                active?.expected = values
            default: ()
            }
            (transition.phase == .ended ? finishDrag : nil)?(false)
        case (.ended, _): finishDrag(reverting: !isEnabled)
        case (.cancelled, _): finishDrag(reverting: true)
        case (.idle, _), (.pending, _), (.active, _): ()
        }
    }

    private func finishDrag(reverting: Bool) {
        switch active.take() {
        case let state?:
            switch (reverting && state.expected == values && state.origin != state.expected, mode) {
            case (true, .single(let value, _)): value.wrappedValue = state.origin.lower
            case (true, .range(let value, _)): value.wrappedValue = state.origin.lower...state.origin.upper
            case (false, _): ()
            }
            onEditingChanged?(false)
        case nil: ()
        }
    }
}
