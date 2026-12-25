public import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SliderMetrics: Hashable, Sendable {
    public enum Layout: Hashable, Sendable {
        case stacked
        case inline(swapsTitle: Bool = false)
    }

    public enum Thumb: Hashable, CaseIterable, Sendable {
        case stepped
        case continuous
    }

    public enum Grab: Hashable, CaseIterable, Sendable {
        case track
        case thumb
    }

    public var layout: Layout = .stacked
    public var thumb: Thumb = .stepped
    public var grab: Grab = .track
    public var feedback: AdjustmentFeedback = .ends
    public var spacing: CGFloat? = nil
    public var thumbDiameter: CGFloat? = nil
    public var trackThickness: CGFloat? = nil
    public var trackPadding: CGFloat? = nil
    public var trackLength: CGFloat = 60
    public var tickSpacing: CGFloat? = nil
    public var tickWidth: CGFloat = 1.5
    public var tickLength: CGFloat = 1.1
    public var neutralTickLength: CGFloat = 1.8
    public var trackColor: SolvedColorScheme.Role = .border
    public var fillColor: SolvedColorScheme.Role = .accent
    public var tickColor: SolvedColorScheme.Role = .secondary
    public var thumbColor: SolvedColorScheme.Role = .canvas
    public var thumbBorderColor: SolvedColorScheme.Role = .border
}

public struct ValueSlider<MinimumLabel: View, MaximumLabel: View>: View {
    private enum Part { case title, track, fields }

    private let title: Text
    @Edited private var values: SIMD2<Double>
    private let scale: NumericScale
    private let limits: ClosedRange<Double>?
    private let leastSpan: Double?
    private let axis: Axis
    private let isReversed: Bool
    private let format: any NumericFormatStyle
    private let unit: Text?
    private let minimumLabel: MinimumLabel
    private let maximumLabel: MaximumLabel

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @State private var isHovered = false
    @State private var isTitleHeld = false
    @State private var thumb: Double?
    @State private var width: CGFloat = 0

    public init(
        _ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale, limits: ClosedRange<Double>? = nil, axis: Axis = .horizontal, isReversed: Bool = false,
        format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil, @ContentBuilder minimumValueLabel: () -> MinimumLabel = { EmptyView() },
        @ContentBuilder maximumValueLabel: () -> MaximumLabel = { EmptyView() }, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        (self.title, self.scale, self.limits, leastSpan, self.axis, self.isReversed, self.format, self.unit) = (Text(title), scale, limits, nil, axis, isReversed, format, unit)
        (minimumLabel, maximumLabel) = (minimumValueLabel(), maximumValueLabel())
        _values = Edited(value.paired, onEditingChanged: onEditingChanged)
    }

    public init(
        _ title: LocalizedStringResource, range: Binding<ClosedRange<Double>>, scale: NumericScale, limits: ClosedRange<Double>? = nil, leastSpan: Double = 0, axis: Axis = .horizontal,
        isReversed: Bool = false, format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil, @ContentBuilder minimumValueLabel: () -> MinimumLabel = { EmptyView() },
        @ContentBuilder maximumValueLabel: () -> MaximumLabel = { EmptyView() }, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        (self.title, self.scale, self.limits, self.leastSpan, self.axis, self.isReversed, self.format, self.unit) = (Text(title), scale, limits, leastSpan, axis, isReversed, format, unit)
        (minimumLabel, maximumLabel) = (minimumValueLabel(), maximumValueLabel())
        _values = Edited(range.ends, onEditingChanged: onEditingChanged)
    }

    private var parts: [AdjustableAxis] {
        switch leastSpan {
        case nil: [AdjustableAxis(title, on: scale, limits: limits, format: format, unit: unit).along(axis)]
        case let span?:
            zip([Text("Lower bound", bundle: .module), Text("Upper bound", bundle: .module)], values.limits(on: scale.restricted(to: limits), leastSpan: span)).map { name, limits in
                AdjustableAxis(name, on: scale, limits: limits, format: format, unit: unit).along(axis)
            }
        }
    }

    public var body: some View {
        let spacing = theme.slider.spacing ?? theme.spacing.xs
        Group {
            switch theme.slider.layout {
            case .stacked:
                VStack(alignment: .leading, spacing: spacing) {
                    HStack(spacing: spacing) {
                        name
                        Spacer(minLength: spacing)
                        fields
                    }
                    track
                }
            case .inline(let swapsTitle):
                let isSwapped = swapsTitle && !isTitleHeld && (isHovered || $values.isActive)
                HStack(spacing: spacing) {
                    ForEach(isSwapped ? [Part.fields, .track] : [.title, .track, .fields], id: \.self) { part in
                        switch part {
                        case .title: name
                        case .track: track.onHoverIntent(dwell: HoverDwell(enterDelay: .milliseconds(500), exitDelay: .milliseconds(250))) { isHovered = $0 }
                        case .fields: fields
                        }
                    }
                }.motionAnimation(.snappy, value: isSwapped).onChange(of: $values.isActive) { _, isActive in isTitleHeld = isTitleHeld && isActive }
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    // --- [PARTS]

    private var name: some View {
        title.font(theme.typography.callout).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).modifier(
            Adjusting(session: $values, parts: parts, pointer: .steps(), feedback: theme.slider.feedback, onHold: { _ in isTitleHeld = true })
        ).allowsHitTesting(leastSpan == nil).accessibilityHidden(true)
    }

    private var fields: some View {
        ForEach(parts.enumerated(), id: \.offset) { index, part in
            NumberField(part.title, value: Edited($values.part(\.[index].paired)), scale: part.admitted, format: format, unit: unit, scrubbing: scale.isBounded ? nil : axis)
        }.environment(\.fieldChrome, .inset)
    }

    @ContentBuilder private var track: some View {
        switch scale.isBounded {
        case true:
            AnyLayout(along: axis, spacing: theme.slider.spacing ?? theme.spacing.xs) {
                end(isMaximum: startsAtMaximum)
                Group {
                    switch leastSpan == nil && axis == .horizontal && !isReversed {
                    case true: systemSlider(parts[0])
                    case false: SliderTrack(session: $values, parts: parts, isReversed: isReversed) { Capsule().fill(.theme(theme.slider.trackColor)) }
                    }
                }
                end(isMaximum: !startsAtMaximum)
            }
        case false: EmptyView()
        }
    }

    private var startsAtMaximum: Bool { (axis == .horizontal) == isReversed }

    private func end(isMaximum: Bool) -> some View {
        Group {
            switch isMaximum {
            case true: maximumLabel
            case false: minimumLabel
            }
        }.foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
    }

    private func systemSlider(_ part: AdjustableAxis) -> some View {
        Slider(value: Binding(get: { thumb ?? scale.clamp(values.x) }, set: move), in: scale.range, neutralValue: scale.neutral, enabledBounds: part.admitted.range) {
            title
        } ticks: {
            SliderTickContentForEach(scale.ticks(fitting: Int(width / (theme.slider.tickSpacing ?? theme.spacing.lg))), id: \.self) { SliderTick($0) }
        } onEditingChanged: { began in
            began ? $values.begin() : $values.end()
            withAnimation(theme.motion.animation(.micro, policy: motionPolicy)) { thumb = nil }
        }.labelsHidden().onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { measured in
            width = measured
        }.modifier(AdjustingByKey(session: $values, parts: parts, pointer: .position())).accessibilityValue(part.describe(values.x, locale)).accessibilityAdjustableAction { direction in
            $values.set(SIMD2(part.admitted.advance(values.x, by: direction == .increment ? 1 : -1), 0))
        }
    }

    private func move(to position: Double) {
        thumb = theme.slider.thumb == .continuous && $values.isActive ? position : nil
        $values.binding.wrappedValue = SIMD2(parts[0].admitted.resting(at: position), 0)
    }
}

struct SliderTrack<Track: View>: View {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    var isReversed = false
    var showsScale = true
    @ContentBuilder let track: Track

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focused: Int?

    var body: some View {
        let metrics = theme.slider
        let (axis, scale) = (parts[0].axis, parts[0].scale)
        let diameter = metrics.thumbDiameter ?? max(theme.spacing.lg, theme.radii.control * 2)
        let thickness = metrics.trackThickness ?? theme.spacing.xs
        let breadth = diameter + 2 * (metrics.trackPadding ?? theme.spacing.xs)
        GeometryReader { proxy in
            let inset = min(diameter, axis == .horizontal ? proxy.size.width : proxy.size.height) / 2
            let area = CGRect(origin: .zero, size: proxy.size).insetBy(dx: axis == .horizontal ? inset : 0, dy: axis == .vertical ? inset : 0)
            let line = AdjustmentTrack(in: area, of: proxy.size, along: axis, isReversed: isReversed, layoutDirection: layoutDirection)
            let placement = { (length: CGFloat, breadth: CGFloat, fraction: Double) in
                SliderPlacement(axis: axis, length: length, breadth: breadth, position: line.position(at: fraction), size: proxy.size)
            }
            let thumbs = parts.indices.map { scale.fraction(of: session.value[$0]) }
            let filled = [parts.count == 1 ? scale.fraction(of: scale.neutral ?? scale.range.lowerBound) : thumbs[0], thumbs[thumbs.count - 1]]
            ZStack {
                track.environment(\.layoutDirection, layoutDirection).modifier(placement(line.length, thickness, 0.5))
                Group {
                    switch showsScale {
                    case true:
                        Capsule().fill(.theme(isEnabled ? metrics.fillColor : .disabled)).modifier(placement(abs(filled[1] - filled[0]) * line.length, thickness, (filled[0] + filled[1]) / 2))
                        ForEach(scale.ticks(fitting: Int(line.length / (metrics.tickSpacing ?? theme.spacing.lg))), id: \.self) { tick in
                            let isNeutral = tick == scale.neutral
                            Capsule().fill(.theme(isNeutral ? metrics.fillColor : metrics.tickColor)).modifier(
                                placement(max(pixelLength, metrics.tickWidth), thickness * (isNeutral ? metrics.neutralTickLength : metrics.tickLength), scale.fraction(of: tick)))
                        }
                    case false: EmptyView()
                    }
                }
                ForEach(thumbs.enumerated(), id: \.offset) { part, place in
                    Circle().fill(.theme(isEnabled ? metrics.thumbColor : .surface)).hairlineBorder(
                        .theme(session.isActive && focused == part ? metrics.fillColor : metrics.thumbBorderColor), in: Circle()
                    ).contentShape(.focusEffect, Circle()).modifier(AdjustingElement(session: session, parts: parts, pointer: .position(isReversed: isReversed), part: part)).focused(
                        $focused, equals: part
                    ).environment(\.layoutDirection, layoutDirection).modifier(placement(diameter, diameter, place)).zIndex(focused == part ? 1 : 0)
                }
            }.environment(\.layoutDirection, .leftToRight).modifier(
                Adjusting(
                    session: session, parts: parts, pointer: .position(in: area, isReversed: isReversed), feedback: metrics.feedback, thumbRadius: diameter / 2, needsThumb: metrics.grab == .thumb,
                    onHold: { focused = $0 }))
        }.frame(
            minWidth: axis == .horizontal ? metrics.trackLength : breadth, maxWidth: axis == .horizontal ? .infinity : breadth, minHeight: axis == .horizontal ? breadth : metrics.trackLength,
            maxHeight: axis == .horizontal ? breadth : .infinity)
    }
}

private struct SliderPlacement: ViewModifier {
    let axis: Axis
    let length: CGFloat
    let breadth: CGFloat
    let position: CGFloat
    let size: CGSize

    func body(content: Content) -> some View {
        switch axis {
        case .horizontal: content.frame(width: length, height: breadth).position(x: position, y: size.height / 2)
        case .vertical: content.frame(width: breadth, height: length).position(x: size.width / 2, y: position)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD2<Double> {
    func limits(on scale: NumericScale, leastSpan: Double) -> [ClosedRange<Double>] {
        let span = Swift.min(Swift.max(leastSpan.isNaN ? 0 : leastSpan, 0), .greatestFiniteMagnitude)
        return [scale.restricted(to: -.infinity...(y - span)).range, scale.restricted(to: (x + span)...(.infinity)).range]
    }
}

extension ClosedRange<Double> {
    fileprivate var ends: SIMD2<Double> {
        get { SIMD2(lowerBound, upperBound) }
        set { self = newValue.min()...newValue.max() }
    }
}
