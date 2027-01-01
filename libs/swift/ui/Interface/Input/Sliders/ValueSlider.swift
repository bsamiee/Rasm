public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct SliderMetrics: Hashable, Sendable {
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
    public var showsThumb: Bool?
    public var readoutFont: Typography.Role = .callout
    public var readoutBackground: SolvedColorScheme.Role?
    public var trackShape: CornerRadii.Tier = .pill
    public var feedback: AdjustmentFeedback = .ends
    public var spacing: CGFloat?
    public var thumbDiameter: CGFloat?
    public var trackThickness: CGFloat?
    public var trackPadding: CGFloat?
    public var trackLength: CGFloat = 60
    public var tickSpacing: CGFloat?
    public var tickWidth: CGFloat = 1.5
    public var tickLength: CGFloat = 1.1
    public var neutralTickLength: CGFloat = 1.8
    public var trackColor: SolvedColorScheme.Role = .border
    public var fillColor: SolvedColorScheme.Role = .accent
    public var tickColor: SolvedColorScheme.Role = .secondary
    public var thumbColor: SolvedColorScheme.Role = .canvas
    public var thumbBorderColor: SolvedColorScheme.Role = .border

    fileprivate var usesNativeTrack: Bool {
        layout.centeredTicks == nil
            && self == Self(layout: layout, hoverDwell: hoverDwell, thumb: thumb, showsThumb: showsThumb, feedback: feedback, spacing: spacing, trackLength: trackLength, tickSpacing: tickSpacing)
    }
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
    private var suggested: (value: Double, help: Text, choice: (title: Text, action: @MainActor () -> Void))?
    private var restoring: (title: Text, action: @MainActor () -> Void)?
    private var display: (@MainActor (Double) -> Text)?
    private var requests: [Binding<Bool>] = []

    @Environment(\.configuredTheme) private var theme
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.surfaceGround) private var ground
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    @State private var isHovered = false
    @State private var isTitleHeld = false
    @State private var entry: Int?
    @State private var readoutSize = CGSize.zero
    @FocusState private var focusedThumb: Int?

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
        let admitted = scale.restricted(to: limits)
        func part(_ name: Text, _ bounds: NumericScale) -> AdjustableAxis {
            switch display {
            case let display?: AdjustableAxis(name, on: scale, admitted: bounds) { value, _ in display(value) }.along(axis)
            case nil: AdjustableAxis(name, on: scale, admitted: bounds, field: leastSpan == nil ? scale.field(in: limits) : bounds, format: format, unit: unit).along(axis)
            }
        }
        return switch leastSpan {
        case nil: [part(title, admitted)]
        case let span?: zip([Text(.lowerBound), Text(.upperBound)], values.limits(on: admitted, leastSpan: span)).map(part)
        }
    }

    private var isEditable: Bool { isEnabled && !$values.isActive }
    private var isCentered: Bool { theme.slider.layout.centeredTicks != nil && scale.isBounded }
    private var isEntering: Bool { entry != nil || requests.contains(where: \.wrappedValue) }
    private var spacing: CGFloat { theme.slider.spacing ?? theme.spacing.xs }

    private func showsReadout(_ parts: [AdjustableAxis]) -> Bool { isCentered && !isEntering && parts.contains(where: \.admitted.canMove) }

    public var body: some View {
        let parts = parts
        layout(parts).accessibilityElement(children: .contain).accessibilityLabel(title, isEnabled: leastSpan != nil).contextMenu { actions }.onDisappear {
            requests.first(where: \.wrappedValue)?.wrappedValue = false
            (entry, isTitleHeld, isHovered) = (nil, false, false)
        }
    }

    public func displayValue(_ content: @escaping @MainActor (Double) -> Text) -> Self {
        var slider = self
        slider.display = content
        return slider
    }

    public func numericEntry<ID: Hashable>(_ focus: FocusState<ID?>.Binding, equals id: ID) -> Self { numericEntry(focus, lower: id, upper: id) }

    public func numericEntry<ID: Hashable>(_ focus: FocusState<ID?>.Binding, lower: ID, upper: ID) -> Self {
        var slider = self
        slider.requests = leastSpan == nil || lower == upper ? [focus.matching(lower)] : [focus.matching(lower), focus.matching(upper)]
        return slider
    }

    public func recommendation(_ value: Double, named name: LocalizedStringResource, reason: Text? = nil, perform: @escaping @MainActor () -> Void) -> Self {
        var slider = self
        let title = Text(name)
        slider.suggested = value.isFinite ? (value, reason ?? title, (title, perform)) : nil
        return slider
    }

    public func reset(_ name: LocalizedStringResource, perform: @escaping @MainActor () -> Void) -> Self {
        var slider = self
        slider.restoring = (Text(name), perform)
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
            let isSwapped = swapsTitle && !isTitleHeld && (isHovered || $values.isEditing || isEntering)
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
                ZStack {
                    scale.isBounded ? slider(parts) : nil
                    showsReadout(parts) ? nil : fields(parts)
                }
            }.theme { theme in theme.adjustment = theme.adjustment.centered }
        }
    }

    // --- [ENTRY]

    private var choices: [(title: Text, action: @MainActor () -> Void)] { [restoring, suggested?.choice].compactMap(\.self) }

    private var actions: some View {
        let revision = $values.revision
        return ForEach(choices.enumerated(), id: \.offset) { _, choice in
            Button {
                (isEditable && revision == $values.revision ? choice.action : nil)?()
            } label: {
                choice.title
            }.disabled(!isEditable)
        }
    }

    private func name(_ parts: [AdjustableAxis]) -> some View {
        title.font(theme.typography.callout).foregroundStyle(.theme(isEnabled ? $values.isEditing ? .accent : .primary : .disabled)).modifier(
            Adjusting(session: $values, parts: parts, pointer: .steps(), feedback: theme.slider.feedback, onCursor: { _, cursor in isTitleHeld = cursor != nil })
        ).allowsHitTesting(leastSpan == nil).accessibilityHidden(true)
    }

    private func focus(_ part: Int) -> Binding<Bool> {
        let local = $entry[equals: part]
        let external = requests.indices.contains(part) ? requests[part] : nil
        return external.map { request in
            Binding(
                get: { @MainActor in request.wrappedValue },
                set: { @MainActor selected in
                    local.commit(selected)
                    request.commit(selected)
                })
        } ?? local
    }

    private func fields(_ parts: [AdjustableAxis]) -> some View {
        HStack(spacing: spacing) {
            ForEach(parts.enumerated(), id: \.offset) { index, part in
                NumberField(
                    part.title, value: Edited($values.part(\.[index])), scale: leastSpan == nil ? scale.field(in: limits) : part.admitted, format: format, unit: unit,
                    scrubbing: scale.isBounded ? nil : axis, display: display, request: focus(index), onDismiss: { focusedThumb = scale.isBounded && part.admitted.canMove ? index : nil }
                ).accessibilityActions { scale.isBounded ? nil : actions }
            }
        }.environment(\.fieldChrome, theme.field.compactChrome)
    }

    // --- [TRACK]

    private var startsAtMaximum: Bool { (axis == .horizontal) == isReversed }

    private func track(_ parts: [AdjustableAxis]) -> some View {
        scale.isBounded
            ? AnyLayout(along: axis, spacing: spacing) {
                end(isMaximum: startsAtMaximum)
                slider(parts)
                end(isMaximum: !startsAtMaximum)
            } : nil
    }

    @ContentBuilder private func slider(_ parts: [AdjustableAxis]) -> some View {
        let metrics = theme.slider
        let plain = leastSpan == nil && axis == .horizontal && !isReversed && suggested == nil && restoring == nil && !scale.requiresProjection
        switch parts.first {
        case let part? where plain && part.admitted.canMove && metrics.usesNativeTrack && theme.adjustment == AdjustmentMetrics():
            NativeSlider(session: $values, part: part).focused($focusedThumb, equals: 0).frame(minWidth: metrics.trackLength).onFieldKey([.return], phases: .down) { press in
                let request = isEditable && press.heldModifiers.isEmpty ? focus(0) : nil
                request?.wrappedValue = true
                return request != nil
            }
        default: adjustableTrack(parts)
        }
    }

    private func adjustableTrack(_ parts: [AdjustableAxis]) -> some View {
        let metrics = theme.slider
        let track = theme.surfaceShape(metrics.trackShape).fill(.theme(metrics.trackColor))
        let begin: @MainActor (Int) -> Void = { part in focus(part).wrappedValue = true }
        let marker = suggested.map { (value: $0.value, help: $0.help, perform: $0.choice.action) }
        let visible = showsReadout(parts)
        return SliderTrack(
            session: $values, parts: parts, isReversed: isReversed, readoutSize: readoutSize, onEdit: isCentered || !requests.isEmpty ? begin : nil, onReset: restoring?.action, actions: choices,
            recommendation: marker, thumbFocus: $focusedThumb, track: track
        ) { frame, fill, thumbs in isCentered ? readout(parts, in: frame, fill: fill, thumbs: thumbs).opacity(visible ? 1 : 0) : nil }
    }

    private func end(isMaximum: Bool, fallback: Text? = nil) -> some View {
        let content = Group { if isMaximum { maximumLabel } else { minimumLabel } }
        return Group(subviews: content) { labels in
            labels.isEmpty ? fallback : nil
            ForEach(labels) { $0 }
        }.foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
    }

    private func readout(_ parts: [AdjustableAxis], in frame: SliderFrame, fill: SliderFrame.Placement, thumbs: [SliderFrame.Placement]) -> some View {
        let metrics = theme.slider
        let inset = metrics.trackPadding?.nonnegativeFinite ?? theme.spacing.xs
        let values = values
        let reading = HStack(spacing: spacing) { ForEach(parts.enumerated(), id: \.offset) { index, part in part.describe(values[index], locale) } }.textRole(metrics.readoutFont).monospacedDigit()
            .fixedSize().padding(.horizontal, inset).onGeometryChange(for: CGSize.self, of: \.size) { readoutSize = $0 }
        let horizontal = axis == .horizontal
        let half = (frame.line.length - axis.oriented(readoutSize.width, readoutSize.height).0) / 2 - spacing - inset
        let radius = (thumbs.first?.size.width ?? 0) / 2
        func room(atMaximum maximum: Bool) -> CGFloat {
            let edge = frame.line.position(at: maximum ? 1 : 0)
            let nearest = thumbs.lazy.map { abs((horizontal ? $0.center.x : $0.center.y) - edge) }.min() ?? frame.line.length
            return min(half, nearest - radius - inset)
        }
        return ZStack {
            AnyLayout(along: axis, spacing: 0) {
                endpoint(isMaximum: startsAtMaximum, values: values, room: room(atMaximum: startsAtMaximum), alignment: horizontal ? .leading : .top)
                Spacer(minLength: 0)
                endpoint(isMaximum: !startsAtMaximum, values: values, room: room(atMaximum: !startsAtMaximum), alignment: horizontal ? .trailing : .bottom)
            }.padding(horizontal ? .horizontal : .vertical, inset + radius)
            metrics.readoutBackground.map { role in theme.surfaceShape(metrics.trackShape).fill(.theme(role)).frame(width: readoutSize.width, height: readoutSize.height) }
            readoutInk(parts, fill: fill, thumbs: thumbs).environment(\.layoutDirection, .leftToRight).mask { reading }
        }
    }

    private func readoutInk(_ parts: [AdjustableAxis], fill: SliderFrame.Placement, thumbs: [SliderFrame.Placement]) -> some View {
        let metrics = theme.slider
        let track = palette[metrics.trackColor].composited(over: ground.resolved(in: palette) ?? palette.visibleCanvas)
        let filled = palette[isEnabled ? metrics.fillColor : .disabled].composited(over: track)
        let paints = [track, filled] + parts.prefix(thumbs.count).map { palette[isEnabled && $0.admitted.canMove ? metrics.thumbColor : .surface].composited(over: filled) }
        let grounds = metrics.readoutBackground.map { role in paints.map { palette[role].composited(over: $0) } } ?? paints
        let preferred = palette[isEnabled ? .primary : .disabled]
        let common = palette.foreground(preferred, on: grounds)
        let ink = { (index: Int) in (common.isMet ? common : palette.foreground(preferred, on: [grounds[index]])).color.swiftUIColor }
        return ZStack {
            ink(0)
            common.isMet ? nil : theme.surfaceShape(metrics.trackShape).fill(ink(1)).modifier(fill)
            ForEach(thumbs.enumerated(), id: \.offset) { index, placement in common.isMet ? nil : Circle().fill(ink(index + 2)).modifier(placement) }
        }
    }

    private func endpoint(isMaximum: Bool, values: SIMD2<Double>, room: CGFloat, alignment: Alignment) -> some View {
        let extreme = isMaximum ? scale.range.upperBound : scale.range.lowerBound
        let isReached = values.x == extreme || leastSpan != nil && values.y == extreme
        let label = display?(extreme) ?? Text(verbatim: format.text(extreme, on: scale, locale: locale))
        return ViewThatFits(in: axis == .horizontal ? .horizontal : .vertical) {
            end(isMaximum: isMaximum, fallback: label).font(theme.typography.caption).monospacedDigit().fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }.frame(width: axis == .horizontal ? max(0, room) : nil, height: axis == .vertical ? max(0, room) : nil, alignment: alignment).opacity(isReached ? 0 : 1)
    }
}

struct SliderTrack<Track: View, Readout: View>: View {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    var isReversed = false
    var showsScale = true
    var readoutSize: CGSize = .zero
    var onEdit: (@MainActor (Int) -> Void)?
    var onReset: (@MainActor () -> Void)?
    var actions: [(title: Text, action: @MainActor () -> Void)] = []
    var recommendation: (value: Double, help: Text, perform: @MainActor () -> Void)?
    var thumbFocus: FocusState<Int?>.Binding?
    let track: Track
    @ContentBuilder let readout: (SliderFrame, SliderFrame.Placement, [SliderFrame.Placement]) -> Readout

    @Environment(\.configuredTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection

    @FocusState private var localFocus: Int?

    @State private var extent = CGSize.zero
    @State private var cursor: (index: Int, value: Double)?
    @State private var isOverRecommendation = false

    private var focused: FocusState<Int?>.Binding { thumbFocus ?? $localFocus }
    private var axis: Axis { parts[0].axis }
    private var scale: NumericScale { parts[0].scale }
    private var centered: Bool? { showsScale ? theme.slider.layout.centeredTicks : nil }
    private var dot: CGFloat { max(theme.slider.tickWidth, pixelLength) }
    private var isMovable: Bool { isEnabled && parts.contains(where: \.admitted.canMove) }

    var body: some View {
        let metrics = theme.slider
        let diameter = metrics.thumbDiameter?.positiveFinite ?? max(theme.spacing.lg, theme.radii.control * 2)
        let padding = metrics.trackPadding?.nonnegativeFinite ?? theme.spacing.xs
        let (readoutLength, readoutBreadth) = axis.oriented(readoutSize.width, readoutSize.height)
        let breadth = max(diameter, readoutBreadth) + 2 * padding
        let thickness = centered == nil ? metrics.trackThickness?.positiveFinite ?? theme.spacing.xs : breadth
        let ring = dot * metrics.neutralTickLength
        let marker = recommendation.flatMap { scale.range.contains($0.value) ? $0 : nil }
        let marksHeight = max(ring, dot * metrics.tickLength) + padding
        let extra = marker == nil ? centered == true ? marksHeight : 0 : max(diameter, marksHeight)
        let showsThumb = metrics.grab == .thumb || (metrics.showsThumb ?? (centered == nil))
        let isHorizontal = axis == .horizontal
        let room = max(metrics.trackLength, readoutLength + (showsThumb ? diameter : 0))
        let (length, cross) = axis.oriented(extent.width, extent.height)
        let inset = min(showsThumb ? diameter : 0, length) / 2
        let (dx, dy) = axis.oriented(inset, 0)
        let area = CGRect(origin: .zero, size: extent).insetBy(dx: dx, dy: dy)
        let line = AdjustmentTrack(in: area, of: extent, along: axis, isReversed: isReversed, layoutDirection: layoutDirection)
        let frame = SliderFrame(axis: axis, line: line, center: cross / 2)
        let values = session.value
        let positions = parts.indices.map { index in
            let held = cursor.flatMap { $0.index == index && metrics.thumb == .continuous ? $0.value : nil }
            return scale.fraction(of: held ?? values[index])
        }
        let from = parts.count == 1 ? scale.fraction(of: scale.neutral ?? scale.range.lowerBound) : positions[0]
        let to = positions[parts.count - 1]
        let fill = frame.placed(abs(to - from) * line.length, thickness, at: (from + to) / 2)
        let thumbs = positions.map { frame.placed(diameter, diameter, at: $0) }
        let adjusting = Adjusting(
            session: session, parts: parts, pointer: .position(in: area, isReversed: isReversed), feedback: metrics.feedback, thumbRadius: diameter / 2, needsThumb: metrics.grab == .thumb,
            onHold: { focused.wrappedValue = $0 }, onEdit: onEdit, onReset: onReset, onCursor: { index, value in cursor = value.map { (index, $0) } })
        let marksFrame = SliderFrame(axis: axis, line: line, center: cross + extra / 2)
        return ZStack {
            track.environment(\.layoutDirection, layoutDirection).modifier(frame.placed(line.length, thickness, at: 0.5)).accessibilityHidden(true)
            Group {
                showsScale ? theme.surfaceShape(metrics.trackShape).fill(.theme(isMovable ? metrics.fillColor : .disabled)).modifier(fill) : nil
                showsScale ? marks(in: centered == nil ? frame : marksFrame, thickness: thickness) : nil
            }.allowsHitTesting(false).accessibilityHidden(true)
            ForEach(thumbs.enumerated(), id: \.offset) { index, placement in thumb(index, isVisible: showsThumb).modifier(placement).zIndex(focused.wrappedValue == index ? 1 : 0) }
            readout(frame, fill, showsThumb ? thumbs : []).environment(\.layoutDirection, layoutDirection).allowsHitTesting(false).accessibilityHidden(true).zIndex(2)
        }.environment(\.layoutDirection, .leftToRight).frame(maxWidth: .infinity, maxHeight: .infinity).modifier(adjusting).onGeometryChange(for: CGSize.self, of: \.size) { extent = $0 }.frame(
            minWidth: isHorizontal ? room : breadth, maxWidth: isHorizontal ? .infinity : breadth, minHeight: isHorizontal ? breadth : room, maxHeight: isHorizontal ? breadth : .infinity
        ).disabled(!isMovable).padding(isHorizontal ? .bottom : layoutDirection == .rightToLeft ? .leading : .trailing, extra).overlay {
            switch marker {
            case let marker?:
                let placement = marksFrame.placed(extra, extra, at: scale.fraction(of: marker.value))
                recommendationButton(marker.perform, help: marker.help, size: max(ring, diameter / 2)).modifier(placement).environment(\.layoutDirection, .leftToRight)
            case nil: EmptyView()
            }
        }
    }

    private func recommendationButton(_ perform: @escaping @MainActor () -> Void, help: Text, size: CGFloat) -> some View {
        let revision = session.revision
        return Button {
            (isEnabled && !session.isActive && session.revision == revision ? perform : nil)?()
        } label: {
            Circle().strokeBorder(.theme(theme.slider.fillColor), lineWidth: isOverRecommendation ? dot : pixelLength).frame(width: size, height: size).frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
        }.buttonStyle(.plain).focusable(false).disabled(session.isActive).help(help).pointerStyle(isEnabled && !session.isActive ? .link : nil).onHoverIntent(isPaused: !isEnabled || session.isActive)
        { isOverRecommendation = $0 }.accessibilityHidden(true)
    }

    @ContentBuilder private func marks(in frame: SliderFrame, thickness: CGFloat) -> some View {
        let metrics = theme.slider
        let ticks = centered == false ? [] : scale.ticks(along: frame.line.length, every: metrics.tickSpacing ?? theme.spacing.lg, includingAttractions: true)
        ForEach(ticks.filter { $0 != recommendation?.value }, id: \.self) { tick in
            let isNeutral = tick == scale.neutral
            let length = isNeutral ? metrics.neutralTickLength : metrics.tickLength
            Capsule().fill(.theme(isNeutral ? metrics.fillColor : metrics.tickColor)).modifier(
                frame.placed(centered == nil ? dot : dot * length, centered == nil ? thickness * length : dot * length, at: scale.fraction(of: tick)))
        }
    }

    private func thumb(_ index: Int, isVisible: Bool) -> some View {
        let (metrics, isMovable) = (theme.slider, isEnabled && parts[index].admitted.canMove)
        let element = AdjustingElement(session: session, parts: parts, pointer: .position(isReversed: isReversed), part: index, actions: actions)
        let border = cursor?.index == index || session.isEditing ? metrics.fillColor : metrics.thumbBorderColor
        return Circle().fill(.theme(isMovable ? metrics.thumbColor : .surface)).hairlineBorder(.theme(border), in: Circle()).opacity(isVisible ? 1 : 0).contentShape(.interaction, Circle())
            .contentShape(.focusEffect, Circle()).modifier(element).focused(focused, equals: index).onFieldKey([.return], phases: .down) { press in
                let edit = isMovable && !session.isActive && press.heldModifiers.isEmpty ? onEdit : nil
                edit?(index)
                return edit != nil
            }.environment(\.layoutDirection, layoutDirection)
    }
}

@MainActor struct SliderFrame {
    struct Placement: ViewModifier {
        let size: CGSize
        let center: CGPoint

        func body(content: Content) -> some View { content.frame(width: size.width, height: size.height).position(center) }
    }

    let axis: Axis
    let line: AdjustmentTrack
    let center: CGFloat

    func placed(_ length: CGFloat, _ breadth: CGFloat, at fraction: Double) -> Placement {
        let (width, height) = axis.oriented(length, breadth)
        let (x, y) = axis.oriented(line.position(at: fraction), center)
        return Placement(size: CGSize(width: width, height: height), center: CGPoint(x: x, y: y))
    }
}

private struct NativeSlider: View {
    let session: EditSession<SIMD2<Double>>
    let part: AdjustableAxis

    @Environment(\.configuredTheme) private var theme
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
        let isKept = isEnabled && hold.map { $0.isCurrent(for: session) && $0.isUndisturbed } != false
        let controlled = slider.sliderThumbVisibility(theme.slider.showsThumb == false ? .hidden : .automatic).labelsHidden().onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .modifier(adjusting).modifier(AdjustingByKey(session: session, parts: [part], pointer: .position())).accessibilityRepresentation {
                AdjustableElement(axis: part, session: session.part(\.x))
            }
        return controlled.onAdjustmentCancel(isEnabled: hold != nil) { end(reverting: true) }.onChange(of: isKept ? part.admitted : nil) { end(reverting: true) }.onDisappear {
            isTracking = false
            end(reverting: true)
        }
    }

    private func move(to value: Double, transaction: Transaction) {
        let target = isTracking ? hold : session
        let isShown = target.map { part.scale.clamp($0.value.x) == value } == true
        thumb = hold != nil && theme.slider.thumb == .continuous ? part.scale.clamp(value) : nil
        (isShown ? nil : target)?.binding.transaction(transaction).wrappedValue = SIMD2(part.admitted.resting(at: value), 0)
    }

    @discardableResult private func end(reverting: Bool) -> Bool {
        let held = hold.take()
        withAnimation(theme.motion.animation(.micro, policy: motionPolicy)) { thumb = nil }
        return held?.end(reverting: reverting) != nil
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
