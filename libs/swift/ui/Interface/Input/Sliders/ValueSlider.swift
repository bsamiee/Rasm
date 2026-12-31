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
        case centered(showsTicks: Bool = true)

        var centeredTicks: Bool? {
            switch self {
            case .centered(let showsTicks): showsTicks
            case .stacked, .inline: nil
            }
        }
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
    public var hoverDwell: HoverDwell = .tooltip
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
    private var suggested: (value: Double, name: LocalizedStringResource, perform: @MainActor () -> Void)?
    private var restoring: (name: LocalizedStringResource, perform: @MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    @State private var isHovered = false
    @State private var isTitleHeld = false
    @State private var entry: (part: Int, revision: UUID?, id: UUID)?
    @State private var readoutSize = CGSize.zero

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double>, scale: NumericScale, limits: ClosedRange<Double>? = nil, axis: Axis = .horizontal, isReversed: Bool = false,
        format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil, @ContentBuilder minimumValueLabel: () -> MinimumLabel = { EmptyView() },
        @ContentBuilder maximumValueLabel: () -> MaximumLabel = { EmptyView() }
    ) {
        self.init(
            title, values: Edited(value).part(\.paired), scale: scale, limits: limits, leastSpan: nil, axis: axis, isReversed: isReversed, format: format, unit: unit,
            minimumLabel: minimumValueLabel(), maximumLabel: maximumValueLabel())
    }

    public init(
        _ title: LocalizedStringResource, range: some EditSource<ClosedRange<Double>>, scale: NumericScale, limits: ClosedRange<Double>? = nil, leastSpan: Double = 0, axis: Axis = .horizontal,
        isReversed: Bool = false, format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil, @ContentBuilder minimumValueLabel: () -> MinimumLabel = { EmptyView() },
        @ContentBuilder maximumValueLabel: () -> MaximumLabel = { EmptyView() }
    ) {
        self.init(
            title, values: Edited(range).part(\.ends), scale: scale, limits: limits, leastSpan: leastSpan, axis: axis, isReversed: isReversed, format: format, unit: unit,
            minimumLabel: minimumValueLabel(), maximumLabel: maximumValueLabel())
    }

    private init(
        _ title: LocalizedStringResource, values: Edited<SIMD2<Double>>, scale: NumericScale, limits: ClosedRange<Double>?, leastSpan: Double?, axis: Axis, isReversed: Bool,
        format: any NumericFormatStyle, unit: Text?, minimumLabel: MinimumLabel, maximumLabel: MaximumLabel
    ) {
        (self.title, _values, self.scale, self.limits, self.leastSpan) = (Text(title), values, scale, limits, leastSpan)
        (self.axis, self.isReversed, self.format, self.unit, self.minimumLabel, self.maximumLabel) = (axis, isReversed, format, unit, minimumLabel, maximumLabel)
    }

    private var parts: [AdjustableAxis] {
        switch leastSpan {
        case nil: [AdjustableAxis(title, on: scale, limits: limits, format: format, unit: unit).along(axis)]
        case let span?:
            zip([Text(.lowerBound), Text(.upperBound)], values.limits(on: scale.restricted(to: limits), leastSpan: span)).map { name, admitted in
                AdjustableAxis(name, on: scale, admitted: admitted, field: admitted, format: format, unit: unit).along(axis)
            }
        }
    }

    private var isEditable: Bool { isEnabled && !$values.isActive }
    private var isCentered: Bool { theme.slider.layout.centeredTicks != nil && scale.isBounded }
    private var spacing: CGFloat { theme.slider.spacing ?? theme.spacing.xs }

    public var body: some View {
        let parts = parts
        let laid = layout(parts).theme { [isCentered] theme in theme.adjustment = isCentered ? theme.adjustment.centered : theme.adjustment }
        laid.accessibilityElement(children: .contain).accessibilityLabel(title).contextMenu { actions }.onChange(of: isEditable ? $values.revision : nil) { _, revision in
            entry = entry.flatMap { $0.revision == revision ? $0 : nil }
        }.onChange(of: scale) { entry = nil }.onDisappear { (entry, isTitleHeld) = (nil, false) }
    }

    public func recommendation(_ value: Double, named name: LocalizedStringResource, perform: @escaping @MainActor () -> Void) -> Self {
        var slider = self
        slider.suggested = value.isFinite ? (value, name, perform) : nil
        return slider
    }

    public func reset(_ name: LocalizedStringResource, perform: @escaping @MainActor () -> Void) -> Self {
        var slider = self
        slider.restoring = (name, perform)
        return slider
    }

    @ContentBuilder private func layout(_ parts: [AdjustableAxis]) -> some View {
        switch theme.slider.layout {
        case .stacked:
            VStack(alignment: .leading, spacing: spacing) {
                HStack(spacing: spacing) {
                    name(parts)
                    Spacer(minLength: spacing)
                    fields(parts)
                }
                track(parts)
            }
        case .inline(let swapsTitle):
            let isSwapped = swapsTitle && !isTitleHeld && (isHovered || $values.isActive)
            HStack(spacing: spacing) {
                ForEach(isSwapped ? [Part.fields, .track] : [.title, .track, .fields], id: \.self) { part in
                    switch part {
                    case .title: name(parts)
                    case .track: track(parts).onHoverIntent(dwell: theme.slider.hoverDwell) { isHovered = $0 }
                    case .fields: fields(parts)
                    }
                }
            }.motionAnimation(.snappy, value: isSwapped)
        case .centered:
            HStack(spacing: spacing) {
                name(parts)
                if isCentered {
                    ZStack {
                        slider(parts)
                        readout(parts).allowsHitTesting(false).accessibilityHidden(true)
                        entry != nil || !parts.contains(where: { $0.admitted.canMove }) ? fields(parts) : nil
                    }
                } else {
                    fields(parts)
                }
            }
        }
    }

    // --- [ENTRY]

    private var choices: [(title: Text, action: @MainActor () -> Void)] { [restoring.map { action($0.name, $0.perform) }, suggested.map { action($0.name, $0.perform) }].compactMap(\.self) }
    private var actions: some View { ForEach(choices.enumerated(), id: \.offset) { _, choice in Button(action: choice.action) { choice.title }.disabled(!isEditable) } }

    private func edit(_ part: Int) { entry = isEditable ? (part, $values.revision, UUID()) : nil }

    private func action(_ name: LocalizedStringResource, _ perform: @escaping @MainActor () -> Void) -> (title: Text, action: @MainActor () -> Void) {
        let revision = $values.revision
        return (Text(name), { (isEditable && revision == $values.revision ? perform : nil)?() })
    }

    private func name(_ parts: [AdjustableAxis]) -> some View {
        title.font(theme.typography.callout).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).modifier(
            Adjusting(session: $values, parts: parts, pointer: .steps(), feedback: theme.slider.feedback, onCursor: { _, cursor in isTitleHeld = cursor != nil })
        ).allowsHitTesting(leastSpan == nil).accessibilityHidden(true)
    }

    private func fields(_ parts: [AdjustableAxis]) -> some View {
        HStack(spacing: spacing) {
            ForEach(parts.enumerated(), id: \.offset) { index, part in
                let request = entry.flatMap { $0.part == index ? $0.id : nil }
                NumberField(
                    part.title, value: Edited($values.part(\.[index].paired)), scale: leastSpan == nil ? scale.field(in: limits) : part.admitted, format: format, unit: unit,
                    scrubbing: scale.isBounded ? nil : axis, request: request, onDismiss: { entry = entry.flatMap { $0.id == request ? nil : $0 } })
            }
        }.environment(\.fieldChrome, .inset).accessibilityActions { scale.isBounded ? nil : actions }
    }

    // --- [TRACK]

    private var ends: [Bool] { (axis == .horizontal) == isReversed ? [true, false] : [false, true] }

    @ContentBuilder private func track(_ parts: [AdjustableAxis]) -> some View {
        if scale.isBounded {
            AnyLayout(along: axis, spacing: spacing) {
                end(isMaximum: ends[0])
                slider(parts)
                end(isMaximum: ends[1])
            }
        }
    }

    @ContentBuilder private func slider(_ parts: [AdjustableAxis]) -> some View {
        let isPlain = leastSpan == nil && axis == .horizontal && !isReversed && choices.isEmpty && !scale.requiresProjection && parts[0].admitted.canMove
        let isStandard = theme.slider.grab == .track && theme.slider.layout.centeredTicks == nil && theme.adjustment == AdjustmentMetrics()
        if isPlain, isStandard {
            NativeSlider(session: $values, part: parts[0])
        } else {
            SliderTrack(
                session: $values, parts: parts, isReversed: isReversed, readoutSize: readoutSize, onEdit: edit, onReset: restoring.map { action($0.name, $0.perform).action }, actions: choices,
                recommendation: suggested?.value
            ) { Capsule().fill(.theme(theme.slider.trackColor)) }
        }
    }

    private func end(isMaximum: Bool, fallback: Text? = nil) -> some View {
        Group { if isMaximum { labels(maximumLabel, fallback: fallback) } else { labels(minimumLabel, fallback: fallback) } }.foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
    }

    private func labels(_ content: some View, fallback: Text?) -> some View {
        Group(subviews: content) { labels in
            labels.isEmpty ? fallback : nil
            ForEach(labels) { $0 }
        }
    }

    private func readout(_ parts: [AdjustableAxis]) -> some View {
        let inset = theme.slider.trackPadding ?? theme.spacing.xs
        let isShown = entry == nil
        let reading = HStack(spacing: spacing) { ForEach(parts.enumerated(), id: \.offset) { index, part in part.describe(values[index], locale) } }
        return AnyLayout(along: axis, spacing: spacing) {
            endpoint(isMaximum: ends[0], alignment: axis == .horizontal ? .leading : .top)
            reading.font(theme.typography.callout).monospacedDigit().fixedSize().padding(.horizontal, inset).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).background(
                .theme(.surface), in: Capsule()
            ).onGeometryChange(for: CGSize.self, of: \.size) { readoutSize = $0 }
            endpoint(isMaximum: ends[1], alignment: axis == .horizontal ? .trailing : .bottom)
        }.padding(axis == .horizontal ? .horizontal : .vertical, inset).opacity(isShown ? 1 : 0)
    }

    private func endpoint(isMaximum: Bool, alignment: Alignment) -> some View {
        let extreme = isMaximum ? scale.range.upperBound : scale.range.lowerBound
        let isReached = parts.indices.contains { values[$0] == extreme }
        let label = Text(verbatim: format.text(extreme, on: scale, locale: locale))
        return ViewThatFits(in: axis == .horizontal ? .horizontal : .vertical) {
            end(isMaximum: isMaximum, fallback: label).font(theme.typography.caption).monospacedDigit().fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }.frame(maxWidth: axis == .horizontal ? .infinity : nil, maxHeight: axis == .vertical ? .infinity : nil, alignment: alignment).opacity(isReached ? 0 : 1)
    }
}

struct SliderTrack<Track: View>: View {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    var isReversed = false
    var showsScale = true
    var readoutSize: CGSize = .zero
    var onEdit: ((Int) -> Void)?
    var onReset: (@MainActor () -> Void)?
    var actions: [(title: Text, action: @MainActor () -> Void)] = []
    var recommendation: Double?
    @ContentBuilder let track: Track

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection

    @FocusState private var focused: Int?

    @State private var cursor: (index: Int, value: Double)?

    private var axis: Axis { parts[0].axis }
    private var scale: NumericScale { parts[0].scale }
    private var centered: Bool? { showsScale ? theme.slider.layout.centeredTicks : nil }
    private var dot: CGFloat { max(theme.slider.tickWidth, pixelLength) }
    private var isMovable: Bool { isEnabled && parts.contains { $0.admitted.canMove } }

    var body: some View {
        let metrics = theme.slider
        let diameter = metrics.thumbDiameter?.positiveFinite ?? max(theme.spacing.lg, theme.radii.control * 2)
        let padding = metrics.trackPadding?.nonnegativeFinite ?? theme.spacing.xs
        let breadth = max(diameter, axis == .horizontal ? readoutSize.height : readoutSize.width) + 2 * padding
        let thickness = centered == nil ? metrics.trackThickness?.positiveFinite ?? theme.spacing.xs : breadth
        let extra = centered == true || recommendation != nil ? dot * metrics.neutralTickLength + padding : 0
        let (room, isHorizontal) = (metrics.trackLength, axis == .horizontal)
        GeometryReader { proxy in
            let inset = min(diameter, isHorizontal ? proxy.size.width : proxy.size.height) / 2
            let area = CGRect(origin: .zero, size: proxy.size).insetBy(dx: isHorizontal ? inset : 0, dy: isHorizontal ? 0 : inset)
            let line = AdjustmentTrack(in: area, of: proxy.size, along: axis, isReversed: isReversed, layoutDirection: layoutDirection)
            let frame = SliderFrame(axis: axis, line: line, size: proxy.size)
            let adjusting = Adjusting(
                session: session, parts: parts, pointer: .position(in: area, isReversed: isReversed), feedback: metrics.feedback, thumbRadius: diameter / 2, needsThumb: metrics.grab == .thumb,
                onHold: { focused = $0 }, onEdit: onEdit, onReset: onReset, onCursor: { index, value in cursor = value.map { (index, $0) } })
            ZStack {
                track.environment(\.layoutDirection, layoutDirection).modifier(frame.placed(line.length, thickness, at: 0.5)).accessibilityHidden(true)
                Group { showsScale ? marks(in: frame, thickness: thickness, offset: (breadth + extra) / 2, ring: extra) : nil }.allowsHitTesting(false).accessibilityHidden(true)
                ForEach(parts.enumerated(), id: \.offset) { index, _ in thumb(index).modifier(frame.placed(diameter, diameter, at: place(of: index))).zIndex(focused == index ? 1 : 0) }
            }.environment(\.layoutDirection, .leftToRight).modifier(adjusting)
        }.frame(minWidth: isHorizontal ? room : breadth, maxWidth: isHorizontal ? .infinity : breadth, minHeight: isHorizontal ? breadth : room, maxHeight: isHorizontal ? breadth : .infinity).padding(
            isHorizontal ? .bottom : .trailing, extra
        ).disabled(!isMovable)
    }

    private func place(of index: Int) -> Double {
        let held = cursor.flatMap { $0.index == index && theme.slider.thumb == .continuous ? $0.value : nil }
        return scale.fraction(of: held ?? session.value[index])
    }

    @ContentBuilder private func marks(in frame: SliderFrame, thickness: CGFloat, offset: CGFloat, ring: CGFloat) -> some View {
        let metrics = theme.slider
        let (from, to) = (parts.count == 1 ? scale.fraction(of: scale.neutral ?? scale.range.lowerBound) : place(of: 0), place(of: parts.count - 1))
        let ticks = centered == false ? [] : scale.ticks(along: frame.line.length, every: metrics.tickSpacing ?? theme.spacing.lg, includingAttractions: true)
        let beside = axis == .horizontal ? CGSize(width: 0, height: offset) : CGSize(width: offset, height: 0)
        Capsule().fill(.theme(isMovable ? metrics.fillColor : .disabled)).modifier(frame.placed(abs(to - from) * frame.line.length, thickness, at: (from + to) / 2))
        ForEach(ticks, id: \.self) { tick in
            let isNeutral = tick == scale.neutral
            let length = isNeutral ? metrics.neutralTickLength : metrics.tickLength
            Capsule().fill(.theme(isNeutral ? metrics.fillColor : metrics.tickColor)).modifier(
                frame.placed(centered == nil ? dot : dot * length, centered == nil ? thickness * length : dot * length, at: scale.fraction(of: tick))
            ).offset(centered == nil ? .zero : beside)
        }
        recommendation.flatMap { scale.range.contains($0) ? scale.fraction(of: $0) : nil }.map { place in
            Circle().strokeBorder(.theme(metrics.fillColor), lineWidth: pixelLength).modifier(frame.placed(ring, ring, at: place)).offset(beside)
        }
    }

    private func thumb(_ index: Int) -> some View {
        let (metrics, isMovable) = (theme.slider, isEnabled && parts[index].admitted.canMove)
        let element = AdjustingElement(session: session, parts: parts, pointer: .position(isReversed: isReversed), part: index, actions: index == 0 ? actions : [])
        let border = cursor?.index == index ? metrics.fillColor : metrics.thumbBorderColor
        return Circle().fill(.theme(isMovable ? metrics.thumbColor : .surface)).hairlineBorder(.theme(border), in: Circle()).contentShape(.focusEffect, Circle()).modifier(element).focused(
            $focused, equals: index
        ).onFieldKey([.return]) { press in
            let edit = isMovable && !session.isActive && press.modifiers.isEmpty ? onEdit : nil
            edit?(index)
            return edit != nil
        }.environment(\.layoutDirection, layoutDirection)
    }
}

@MainActor private struct SliderFrame {
    struct Placement: ViewModifier {
        let size: CGSize
        let center: CGPoint

        func body(content: Content) -> some View { content.frame(width: size.width, height: size.height).position(center) }
    }

    let axis: Axis
    let line: AdjustmentTrack
    let size: CGSize

    func placed(_ length: CGFloat, _ breadth: CGFloat, at fraction: Double) -> Placement {
        let position = line.position(at: fraction)
        return switch axis {
        case .horizontal: Placement(size: CGSize(width: length, height: breadth), center: CGPoint(x: position, y: size.height / 2))
        case .vertical: Placement(size: CGSize(width: breadth, height: length), center: CGPoint(x: size.width / 2, y: position))
        }
    }
}

private struct NativeSlider: View {
    let session: EditSession<SIMD2<Double>>
    let part: AdjustableAxis

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    @State private var isTracking = false
    @State private var hold: EditSession<SIMD2<Double>>?
    @State private var thumb: Double?
    @State private var width: CGFloat = 0

    var body: some View {
        let scale = part.scale
        let position = Binding<Double>(get: { @MainActor in thumb ?? scale.clamp(session.value.x) }, set: { @MainActor value, transaction in move(to: value, transaction: transaction) })
        let slider = Slider(value: position, in: scale.range, neutralValue: scale.neutral, enabledBounds: part.admitted.range) {
            part.title
        } currentValueLabel: {
            part.describe(session.value.x, locale)
        } minimumValueLabel: {
            part.describe(scale.range.lowerBound, locale)
        } maximumValueLabel: {
            part.describe(scale.range.upperBound, locale)
        } ticks: {
            SliderTickContentForEach(scale.ticks(along: width, every: theme.slider.tickSpacing ?? theme.spacing.lg), id: \.self) { SliderTick($0) }
        } onEditingChanged: { isBeginning in
            end(reverting: false)
            (isTracking, hold) = (isBeginning, isBeginning && isEnabled ? session.claim() : nil)
        }
        let adjusting = Adjusting(session: session, parts: [part], pointer: .position(), feedback: theme.slider.feedback, receivesPointer: false)
        let escape: (() -> Void)? = hold == nil ? nil : { end(reverting: true) }
        let isKept = hold?.isCurrent(for: session) != false
        let controlled = slider.labelsHidden().onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }.modifier(adjusting).modifier(
            AdjustingByKey(session: session, parts: [part], pointer: .position())
        ).accessibilityRepresentation { AdjustableElement(axis: part, session: session.part(\.x)) }
        return controlled.onExitCommand(perform: escape).onChange(of: [isEnabled, isKept]) { end(reverting: true) }.onChange(of: part.admitted) { end(reverting: true) }.onDisappear {
            end(reverting: true)
        }
    }

    private func move(to value: Double, transaction: Transaction) {
        let target = isTracking ? hold : session
        let isShown = target.map { part.scale.clamp($0.value.x) == value } == true
        thumb = hold != nil && theme.slider.thumb == .continuous ? part.scale.clamp(value) : nil
        (isShown ? nil : target)?.binding.transaction(transaction).wrappedValue = SIMD2(part.admitted.resting(at: value), 0)
    }

    private func end(reverting: Bool) {
        let held = hold.take()
        withAnimation(theme.motion.animation(.micro, policy: motionPolicy)) { thumb = nil }
        held?.end(reverting: reverting)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD2<Double> {
    func limits(on scale: NumericScale, leastSpan: Double) -> [NumericScale] {
        let span = Swift.min(Swift.max(leastSpan.isNaN ? 0 : leastSpan, 0), .greatestFiniteMagnitude)
        let (lower, upper) = (y - span, x + span)
        return [scale.restricted(to: -.infinity...(lower == y && span > 0 ? y.nextDown : lower)), scale.restricted(to: (upper == x && span > 0 ? x.nextUp : upper)...(.infinity))]
    }
}

extension ClosedRange<Double> {
    fileprivate var ends: SIMD2<Double> {
        get { SIMD2(lowerBound, upperBound) }
        set { self = newValue.min()...newValue.max() }
    }
}
