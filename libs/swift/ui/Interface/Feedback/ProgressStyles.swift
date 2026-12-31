internal import Algorithms
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONFIGURATION]

@MemberwiseInit(.public) public struct MeterSegment<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let value: Double
    public let tint: AdaptiveColor
}

@MemberwiseInit(.public) public struct ProgressMetrics: Hashable, Sendable {
    public var trackThickness: CGFloat? = nil
    public var trackCapHeightScale: CGFloat = 0.5
    public var insetThicknessScale: CGFloat = 0.5
    public var previousDash: [CGFloat] = [1, 2]
    public var idealTrackWidth: CGFloat? = nil
    public var ringLineWidth: CGFloat? = nil
    public var legendSwatchCapHeightScale: CGFloat = 0.5
    public var indeterminateTrackPeriod: TimeInterval = 1.5
    public var indeterminateTrackRestPhase: Double = 0.5
    public var indeterminateTrackSegmentScale: CGFloat = 1.0 / 3.0
    public var indeterminateRingPeriod: TimeInterval = 1.2
    public var indeterminateRingArcFraction: Double = 0.28
    public var reducedOpacity: Double = 0.4
}

public struct MeterOptions: Sendable {
    public enum Form: Hashable, Sendable {
        case track
        case rule

        fileprivate var outline: AnyShape {
            switch self {
            case .track: AnyShape(Capsule())
            case .rule: AnyShape(Rectangle())
            }
        }
    }

    public enum Currency: Hashable, Sendable {
        case live
        case previous
    }

    public enum LabelLayout: Hashable, Sendable {
        case stacked
        case inline
    }

    @MemberwiseInit(.public) public struct Inset: Identifiable, Equatable, Sendable {
        public let id: String
        public let value: Double
        public let tint: AdaptiveColor
    }

    let form: Form
    let edge: Edge
    let thickness: CGFloat?
    let tint: AnyShapeStyle
    let insets: [Inset]
    let currency: Currency
    public var thresholds: [(key: SolvedColorScheme.Role, value: Double)]
    let labels: LabelLayout

    public init(
        _ form: Form = .track, from edge: Edge = .leading, thickness: CGFloat? = nil, tint: some ShapeStyle = SolvedColorScheme.Role.accent, insets: [Inset] = [], currency: Currency = .live,
        thresholds: KeyValuePairs<SolvedColorScheme.Role, Double> = [:], labels: LabelLayout = .stacked
    ) {
        (self.form, self.edge, self.thickness, self.tint) = (form, edge, thickness, AnyShapeStyle(tint))
        (self.insets, self.currency, self.thresholds, self.labels) = (insets, currency, Array(thresholds), labels)
    }

    func threshold(reachedBy fraction: Double) -> SolvedColorScheme.Role? {
        thresholds.lazy.filter { _, threshold in threshold >= 0 && threshold <= fraction }.max { lhs, rhs in lhs.value < rhs.value }?.key
    }

    @ContentBuilder fileprivate func qualifiers(at fraction: Double?) -> some View {
        fraction.flatMap(threshold(reachedBy:))?.status.label.map { Text($0) }
        currency == .previous ? Text("Previous reading", bundle: .module) : nil
    }
}

// --- [STYLES]

public struct MeterStyle: GaugeStyle {
    fileprivate let options: MeterOptions

    @Environment(\.theme) private var theme

    public static func labelRole(for controlSize: ControlSize) -> Typography.Role {
        switch controlSize {
        case .mini, .small: .caption
        case .large, .extraLarge: .body
        case .regular, _: .subheadline
        }
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fraction = min(1, configuration.value.nonnegativeFinite ?? 0)
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            Meter(options: options, fraction: fraction, restarts: false, label: configuration.label, value: configuration.currentValueLabel)
            switch (configuration.minimumValueLabel, configuration.maximumValueLabel) {
            case (nil, nil): EmptyView()
            case (let minimum, let maximum):
                HStack(alignment: .firstTextBaseline) {
                    minimum
                    Spacer(minLength: theme.spacing.sm)
                    maximum
                }.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary)
            }
        }.accessibilityRepresentation {
            Gauge(value: fraction) {
                configuration.label
            } currentValueLabel: {
                configuration.currentValueLabel
                options.qualifiers(at: fraction)
            } minimumValueLabel: {
                ReadingBound.minimum(configuration.minimumValueLabel)
            } maximumValueLabel: {
                ReadingBound.maximum(configuration.maximumValueLabel)
            }.gaugeStyle(.automatic)
        }.accessibilityAddTraits(options.currency == .live ? .updatesFrequently : [])
    }
}

private enum ReadingBound: View {
    case minimum(GaugeStyleConfiguration.MinimumValueLabel?)
    case maximum(GaugeStyleConfiguration.MaximumValueLabel?)

    var body: some View {
        switch self {
        case .minimum(let label): label
        case .maximum(let label): label
        }
    }
}

public struct MeterProgressViewStyle: ProgressViewStyle {
    fileprivate let options: MeterOptions

    public func makeBody(configuration: Configuration) -> some View {
        Meter(options: options, fraction: configuration.fraction, restarts: true, label: configuration.label, value: configuration.currentValueLabel).spoken(
            as: configuration.fraction, label: configuration.label, value: configuration.currentValueLabel, options: options)
    }
}

struct MeterReading: Equatable, Sendable {
    let values: [Double]
    let capacity: Double?
    let total: Double

    init(values: [Double], capacity: Double? = nil) {
        self.values = values.map { $0.nonnegativeFinite ?? 0 }
        self.capacity = capacity.flatMap(\.nonnegativeFinite)
        total = self.values.reduce(0, +)
    }

    var isOverCapacity: Bool { capacity.map { limit in total > limit } ?? false }

    var fill: Double {
        switch capacity {
        case 0: 0
        case _ where total == 0: 0
        case let limit?: min(1, total / limit)
        case nil: 1
        }
    }

    func pixelBoundaries(totalPixels: CGFloat) -> [CGFloat] {
        let filled = ((totalPixels.nonnegativeFinite ?? 0).rounded(.down) * fill).rounded()
        let scale = total.isFinite ? 1 : values.max() ?? 1
        let cumulative = values.reductions(0.0) { running, value in running + value / scale }
        let weight = max(cumulative.last ?? 0, .leastNonzeroMagnitude)
        return cumulative.dropFirst().map { running in (filled * min(1, running / weight)).rounded() }
    }
}

public struct SegmentedProgressViewStyle<ID: Hashable & Sendable>: ProgressViewStyle {
    let segments: [MeterSegment<ID>]
    let capacity: Double?
    let showsLegend: Bool

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.fontResolutionContext) private var fontContext

    public func makeBody(configuration: Configuration) -> some View {
        let reading = MeterReading(values: segments.map(\.value), capacity: capacity)
        let includesVisibleLegend = showsLegend || differentiateWithoutColor
        let role = MeterStyle.labelRole(for: controlSize)
        let size = max(pixelLength, theme.typography.opticalCapHeight(for: .caption, in: fontContext) * theme.progress.legendSwatchCapHeightScale)
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .horizontal, role: role, valueTone: reading.isOverCapacity ? .warning : .secondary)
            reading.capacity.flatMap { limit in
                reading.isOverCapacity
                    ? Label {
                        reading.total.isFinite ? Text("\(Text(reading.total, format: .number)) of \(Text(limit, format: .number))", bundle: .module) : Text("Over capacity", bundle: .module)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                    }.font(theme.typography.caption).foregroundStyle(theme.colors.warning).accessibilityElement(children: .combine).accessibilityValue(Text(.warning)) : nil
            }
            MeterTrack(options: MeterOptions()) { size in
                let ends = reading.pixelBoundaries(totalPixels: size.width / pixelLength)
                HStack(spacing: 0) {
                    ForEach(segments.enumerated(), id: \.element.id) { index, segment in
                        let start = ends[..<index].last ?? 0
                        let width = ends[index] - start
                        Rectangle().fill(segment.tint).frame(width: width * pixelLength).overlay(alignment: .leading) {
                            Rectangle().fill(.background).frame(width: differentiateWithoutColor && start > 0 && width >= 2 ? pixelLength : 0)
                        }
                    }
                }
            }.accessibilityChildren { includesVisibleLegend ? nil : ForEach(segments) { segment in Text("\(Text(segment.title)): \(Text(segment.value, format: .number))", bundle: .module) } }
                .accessibilityHidden(includesVisibleLegend)
            includesVisibleLegend
                ? FlowLayout(spacing: theme.spacing.md, lineSpacing: theme.spacing.xs) {
                    ForEach(segments) { segment in
                        HStack(spacing: theme.spacing.xs) {
                            Circle().fill(segment.tint).frame(width: size, height: size).accessibilityHidden(true)
                            Text(segment.title).foregroundStyle(theme.colors.primary)
                            Text(segment.value, format: .number).monospacedDigit().foregroundStyle(theme.colors.secondary)
                        }.font(theme.typography.caption).accessibilityElement(children: .combine)
                    }
                } : nil
        }.accessibilityElement(children: .contain)
    }
}

public struct RingProgressViewStyle: ProgressViewStyle {
    let diameter: CGFloat?
    let lineWidth: CGFloat?
    let tint: AnyShapeStyle

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext

    public func makeBody(configuration: Configuration) -> some View {
        let role = MeterStyle.labelRole(for: controlSize)
        let size = diameter?.positiveFinite ?? (theme.typography.font(for: role).resolve(in: fontContext).pointSize + theme.spacing.sm)
        HStack(spacing: theme.spacing.sm) {
            ProgressRing(fraction: configuration.fraction, diameter: size, lineWidth: lineWidth?.positiveFinite ?? theme.progress.ringLineWidth ?? theme.spacing.xxs, tint: tint)
            ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .vertical, role: role)
        }.spoken(as: configuration.fraction, label: configuration.label, value: configuration.currentValueLabel)
    }
}

public struct InlineTaskProgressViewStyle: ProgressViewStyle {
    let onCancel: (@MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public func makeBody(configuration: Configuration) -> some View {
        let firstRole: Typography.Role = configuration.label == nil && configuration.currentValueLabel != nil ? .caption : .callout
        let strokeWidth = theme.progress.ringLineWidth ?? theme.spacing.xxs
        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
                ProgressRing(
                    fraction: configuration.fraction, diameter: theme.typography.opticalCapHeight(for: firstRole, in: fontResolutionContext) + 2 * strokeWidth, lineWidth: strokeWidth,
                    tint: AnyShapeStyle(.theme(.accent)))
                ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .vertical, role: .callout).firstTextMidlineGuide(role: firstRole)
            }.spoken(as: configuration.fraction, label: configuration.label, value: configuration.currentValueLabel)
            Spacer(minLength: theme.spacing.sm)
            onCancel.map { cancel in
                Button(LocalizedStringResource.cancel, systemImage: "xmark", action: cancel).labelStyle(.iconOnly).font(theme.typography.caption).buttonStyle(.borderless).help(Text(.cancel))
            }
        }.accessibilityElement(children: .contain)
    }
}

// --- [DRAWING]

private struct Meter<Label: View, Value: View>: View {
    let options: MeterOptions
    let fraction: Double?
    let restarts: Bool
    let label: Label?
    let value: Value?

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.prefersStackedText) private var prefersStackedText
    @Environment(\.labelsVisibility) private var labelsVisibility

    var body: some View {
        let metrics = theme.progress
        let reached = fraction.flatMap(options.threshold(reachedBy:))
        let tint = reached.map { AnyShapeStyle(.theme($0)) } ?? options.tint
        let track = AnyLayout(along: options.edge.isHorizontal ? .vertical : .horizontal, spacing: theme.spacing.xxs * metrics.insetThicknessScale) {
            MeterTrack(options: options) { size in
                switch fraction {
                case let fraction?: MeterFill(options: options, fraction: fraction, tint: tint, size: size, timing: restarts && fraction == 0 ? .instant : .snappy)
                case nil:
                    AmbientCycle(period: metrics.indeterminateTrackPeriod, rest: metrics.indeterminateTrackRestPhase) { phase in
                        IndeterminateMark(options: options, tint: tint, size: size, scale: metrics.indeterminateTrackSegmentScale, phase: phase)
                    } still: {
                        MeterFill(options: options, fraction: nil, tint: tint, size: size)
                    }
                }
            }
            ForEach(options.insets) { inset in
                MeterTrack(options: options, scale: metrics.insetThicknessScale) { size in MeterFill(options: options, fraction: inset.value, tint: AnyShapeStyle(inset.tint), size: size) }
                    .environment(\.meterTrackStyle, AnyShapeStyle(.clear))
            }
        }
        let labels = ReadingLabels(label: label, value: value, axis: .horizontal, role: MeterStyle.labelRole(for: controlSize), status: reached)
        let stacked = VStack(alignment: .leading, spacing: theme.spacing.xs) {
            labels
            track
        }
        Group {
            switch (labelsVisibility, options.edge.isHorizontal, options.labels) {
            case (.hidden, _, _): track
            case (_, false, _):
                VStack(spacing: theme.spacing.xs) {
                    track
                    labels.fixedSize()
                }
            case (_, true, .inline) where !prefersStackedText:
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.sm) {
                        labels.renderedLabel
                        track
                        labels.renderedValue
                    }
                    stacked
                }
            default: stacked
            }
        }
    }
}

private struct MeterFill: View {
    let options: MeterOptions
    let fraction: Double?
    let tint: AnyShapeStyle
    let size: CGSize
    var timing = Motion.Timing.snappy

    @Environment(\.theme.progress) private var metrics
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        let (edge, form, reading) = (options.edge, options.form, fraction ?? 1)
        let (length, thickness) = edge.oriented(size.width, size.height)
        let filled = reading >= 1 ? length : min(length, max(reading > 0 ? thickness : 0, (length * (reading.nonnegativeFinite ?? 0)).rounded(toPixel: pixelLength)))
        let (width, height) = edge.oriented(filled, thickness)
        let dash = fraction != nil && options.currency == .previous ? metrics.previousDash.compactMap(\.positiveFinite) : []
        CenterLine(isHorizontal: edge.isHorizontal).stroke(tint, style: StrokeStyle(lineWidth: thickness, lineCap: form == .track && dash.isEmpty ? .round : .butt, dash: dash)).clipShape(form.outline)
            .frame(width: width, height: height).motionAnimation(timing, value: fraction, fallback: .cut)
    }
}

struct IndeterminateMark: View {
    let options: MeterOptions
    let tint: AnyShapeStyle
    let size: CGSize
    let scale: CGFloat
    let phase: Double

    var body: some View {
        let edge = options.edge
        let (length, thickness) = edge.oriented(size.width, size.height)
        let mark = min(length, max(length * scale, thickness))
        let (width, height) = edge.oriented(mark, thickness)
        let travelled = ((length + mark) * phase - mark) * (edge == .leading || edge == .top ? 1 : -1)
        let (x, y) = edge.oriented(travelled, 0)
        MeterFill(options: options, fraction: nil, tint: tint, size: CGSize(width: width, height: height)).offset(x: x, y: y)
    }
}

private struct CenterLine: Shape {
    let isHorizontal: Bool

    func path(in rect: CGRect) -> Path {
        let ends = isHorizontal ? [CGPoint(x: rect.minX, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY)] : [CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY)]
        return Path { path in path.addLines(ends) }
    }
}

private struct ReadingLabels<Label: View, Value: View>: View {
    let label: Label?
    let value: Value?
    let axis: Axis
    let role: Typography.Role
    var valueTone = SolvedColorScheme.Role.secondary
    var status: SolvedColorScheme.Role?

    @Environment(\.theme) private var theme
    @Environment(\.prefersStackedText) private var prefersStackedText

    private var layoutAxis: Axis { prefersStackedText ? .vertical : axis }

    var renderedLabel: some View { label?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.primary).firstTextMidlineGuide(role: role) }

    var renderedValue: some View { readingValue(role: layoutAxis == .vertical ? .caption : role) }

    @ContentBuilder var body: some View {
        let vertical = VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            renderedLabel
            readingValue(role: .caption)
        }
        switch layoutAxis {
        case .vertical: vertical
        case .horizontal:
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                    renderedLabel
                    value == nil && status == nil ? nil : Spacer(minLength: 0)
                    renderedValue
                }
                vertical
            }
        }
    }

    private func readingValue(role: Typography.Role) -> some View {
        HStack(spacing: theme.spacing.xxs) {
            status.flatMap { role in role.status.symbol.map { Image(systemName: $0).foregroundStyle(.theme(role)).accessibilityHidden(true) } }
            value?.monospacedDigit().foregroundStyle(theme.colors[valueTone]).contentTransition(.opacity)
        }.font(theme.typography.font(for: role))
    }
}

private struct MeterTrack<Fill: View>: View {
    let options: MeterOptions
    var scale: CGFloat = 1
    @ContentBuilder let fill: (CGSize) -> Fill

    @Environment(\.theme) private var theme
    @Environment(\.meterTrackStyle) private var trackStyle
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.hairlineWidth) private var hairline

    private var natural: CGFloat {
        switch options.form {
        case .track: theme.typography.opticalCapHeight(for: MeterStyle.labelRole(for: controlSize), in: fontContext) * theme.progress.trackCapHeightScale
        case .rule: theme.spacing.xxs
        }
    }

    var body: some View {
        let (edge, metrics) = (options.edge, theme.progress)
        let depth = max(pixelLength, ((options.thickness ?? metrics.trackThickness ?? natural) * scale).rounded(toPixel: pixelLength))
        let ideal = metrics.idealTrackWidth ?? theme.spacing.xxl * 4
        let (width, height) = edge.oriented(CGFloat?.none, depth)
        let (idealWidth, idealHeight) = edge.oriented(ideal, CGFloat?.none)
        let (ruleWidth, ruleHeight) = edge.oriented(CGFloat?.none, options.form == .track ? nil : hairline)
        GeometryReader { geometry in fill(geometry.size).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge.unitPoint.alignment) }.background(
            alignment: edge.isHorizontal ? .bottom : .leading
        ) { Rectangle().fill(trackStyle).frame(width: ruleWidth, height: ruleHeight) }.clipShape(options.form.outline).frame(idealWidth: idealWidth, idealHeight: idealHeight).frame(
            width: width, height: height)
    }
}

private struct ProgressRing: View {
    let fraction: Double?
    let diameter: CGFloat
    let lineWidth: CGFloat
    let tint: AnyShapeStyle

    @Environment(\.theme.progress) private var metrics
    @Environment(\.meterTrackStyle) private var trackStyle
    @Environment(\.pixelLength) private var pixelLength

    private var strokeWidth: CGFloat { min(diameter / 2, max(pixelLength, lineWidth)) }

    var body: some View {
        ZStack {
            Circle().strokeBorder(trackStyle, lineWidth: strokeWidth)
            switch fraction {
            case let fraction?: arc(length: fraction, turn: 0).motionAnimation(fraction == 0 ? .instant : .snappy, value: fraction, fallback: .cut)
            case nil:
                AmbientCycle(period: metrics.indeterminateRingPeriod, rest: 0) { phase in
                    arc(length: metrics.indeterminateRingArcFraction, turn: phase)
                } still: {
                    arc(length: 1, turn: 0)
                }
            }
        }.frame(width: diameter, height: diameter)
    }

    private func arc(length: Double, turn: Double) -> some View {
        Circle().inset(by: strokeWidth / 2).trim(from: 0, to: min(1, max(0, length))).stroke(tint, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)).rotationEffect(
            .degrees(360 * turn - 90))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var meterTrackStyle: AnyShapeStyle = .init(.fill.tertiary) }

extension ProgressViewStyleConfiguration { fileprivate var fraction: Double? { fractionCompleted.flatMap { fraction in fraction.isFinite ? min(1, max(0, fraction)) : nil } } }

extension Edge { fileprivate func oriented<Length>(_ length: Length, _ thickness: Length) -> (Length, Length) { isHorizontal ? (length, thickness) : (thickness, length) } }

extension View {
    fileprivate func spoken(as fraction: Double?, label: (some View)?, value: (some View)?, options: MeterOptions = MeterOptions()) -> some View {
        accessibilityRepresentation {
            ProgressView(value: fraction) {
                label
            } currentValueLabel: {
                value
                options.qualifiers(at: fraction)
            }.progressViewStyle(.linear)
        }.accessibilityAddTraits(options.currency == .live ? .updatesFrequently : [])
    }
}

extension GaugeStyle where Self == MeterStyle { public static func meter(_ options: MeterOptions = MeterOptions()) -> Self { Self(options: options) } }

extension ProgressViewStyle {
    public static func meter(_ options: MeterOptions = MeterOptions()) -> Self where Self == MeterProgressViewStyle { Self(options: options) }

    public static func segmented<ID>(_ segments: [MeterSegment<ID>], capacity: Double? = nil, showsLegend: Bool = true) -> Self where Self == SegmentedProgressViewStyle<ID> {
        let known = segments.uniqued(on: \.id).map { MeterSegment(id: $0.id, title: $0.title, value: $0.value.nonnegativeFinite ?? 0, tint: $0.tint) }
        return Self(segments: known, capacity: capacity, showsLegend: showsLegend)
    }

    public static func ring<Tint: ShapeStyle>(diameter: CGFloat? = nil, lineWidth: CGFloat? = nil, tint: Tint = HierarchicalShapeStyle.primary) -> Self where Self == RingProgressViewStyle {
        Self(diameter: diameter, lineWidth: lineWidth, tint: AnyShapeStyle(tint))
    }

    public static func inlineTask(onCancel: (@MainActor () -> Void)? = nil) -> Self where Self == InlineTaskProgressViewStyle { Self(onCancel: onCancel) }
}
