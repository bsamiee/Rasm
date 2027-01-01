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
    public var timing: Motion.Timing = .snappy
    public var trackThickness: CGFloat? = nil
    public var trackCapHeightScale: CGFloat = 0.5
    public var insetThicknessScale: CGFloat = 0.5
    public var previousDash: [CGFloat] = [1, 2]
    public var idealTrackWidth: CGFloat? = nil
    public var ringLineWidth: CGFloat? = nil
    public var ringStartAngle: Angle = .degrees(-90)
    public var legendSwatchCapHeightScale: CGFloat = 0.5
    public var indeterminateTrackPeriod: TimeInterval = 1.5
    public var indeterminateTrackRestPhase: Double = 0.5
    public var indeterminateTrackSegmentScale: CGFloat = 1.0 / 3.0
    public var indeterminateRingPeriod: TimeInterval = 1.2
    public var indeterminateRingArcFraction: Double = 0.28
    public var reducedOpacity: Double = 0.4
    public var cancelSymbol: String = "xmark"
    public var taskTint: SolvedColorScheme.Role = .accent
}

public struct MeterOptions: Sendable {
    private static let defaultLabels = Dictionary(uniqueKeysWithValues: Notice.Severity.allCases.map { ($0.role, $0.label) })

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

    public var form: Form
    public var edge: Edge
    public var thickness: CGFloat?
    public var tint: AnyShapeStyle
    public let insets: [Inset]
    public var currency: Currency
    public var thresholds: [(key: SolvedColorScheme.Role, value: Double)]
    public var thresholdLabels: [SolvedColorScheme.Role: LocalizedStringResource]
    public var labels: LabelLayout

    public init(
        _ form: Form = .track, from edge: Edge = .leading, thickness: CGFloat? = nil, tint: some ShapeStyle = SolvedColorScheme.Role.accent, insets: [Inset] = [], currency: Currency = .live,
        thresholds: KeyValuePairs<SolvedColorScheme.Role, Double> = [:], thresholdLabels: [SolvedColorScheme.Role: LocalizedStringResource]? = nil, labels: LabelLayout = .stacked
    ) {
        (self.form, self.edge, self.thickness, self.tint) = (form, edge, thickness, AnyShapeStyle(tint))
        (self.insets, self.currency, self.thresholds, self.labels) = (insets.uniqued(on: \.id), currency, Array(thresholds), labels)
        self.thresholdLabels = thresholdLabels ?? Self.defaultLabels
    }

    func threshold(reachedBy fraction: Double) -> SolvedColorScheme.Role? {
        thresholds.lazy.filter { _, threshold in threshold.nonnegativeFinite != nil && threshold <= fraction }.max { lhs, rhs in lhs.value < rhs.value }?.key
    }

    @ContentBuilder fileprivate func qualifiers(at fraction: Double?) -> some View {
        fraction.flatMap(threshold(reachedBy:)).flatMap { thresholdLabels[$0] }.map { Text($0) }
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
        let fraction = configuration.value.unitFraction ?? 0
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
                bound(.leading, in: configuration)
            } maximumValueLabel: {
                bound(.trailing, in: configuration)
            }.gaugeStyle(.automatic)
        }.accessibilityAddTraits(options.currency == .live ? .updatesFrequently : [])
    }

    @ContentBuilder private func bound(_ edge: HorizontalEdge, in configuration: Configuration) -> some View {
        switch edge {
        case .leading: configuration.minimumValueLabel
        case .trailing: configuration.maximumValueLabel
        }
    }
}

public struct MeterProgressViewStyle: ProgressViewStyle {
    fileprivate let options: MeterOptions

    public func makeBody(configuration: Configuration) -> some View {
        Meter(options: options, fraction: configuration.fraction, restarts: true, label: configuration.label, value: configuration.currentValueLabel).spoken(configuration, options: options)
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
    @Environment(\.prefersStackedText) private var prefersStackedText
    @Environment(\.fontResolutionContext) private var fontContext

    public func makeBody(configuration: Configuration) -> some View {
        let reading = MeterReading(values: segments.map(\.value), capacity: capacity)
        let includesVisibleLegend = showsLegend || differentiateWithoutColor
        let role = MeterStyle.labelRole(for: controlSize)
        let size = max(pixelLength, theme.typography.opticalCapHeight(for: .caption, in: fontContext) * theme.progress.legendSwatchCapHeightScale)
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            ReadingLabels(theme: theme, label: configuration.label, value: configuration.currentValueLabel, role: role, valueTone: reading.isOverCapacity ? .warning : .secondary).row(
                stacking: prefersStackedText)
            reading.capacity.flatMap { limit in
                reading.isOverCapacity
                    ? Label {
                        reading.total.isFinite ? Text("\(Text(reading.total, format: .number)) of \(Text(limit, format: .number))", bundle: .module) : Text("Over capacity", bundle: .module)
                    } icon: {
                        theme.statusSymbols[.warning].map { Glyph($0) }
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
            }.accessibilityChildren {
                includesVisibleLegend
                    ? nil : ForEach(segments.enumerated(), id: \.element.id) { index, segment in Text("\(Text(segment.title)): \(Text(reading.values[index], format: .number))", bundle: .module) }
            }.accessibilityHidden(includesVisibleLegend)
            includesVisibleLegend
                ? FlowLayout(spacing: theme.spacing.md, lineSpacing: theme.spacing.xs) {
                    ForEach(segments.enumerated(), id: \.element.id) { index, segment in
                        HStack(spacing: theme.spacing.xs) {
                            Circle().fill(segment.tint).frame(width: size, height: size).accessibilityHidden(true)
                            Text(segment.title).foregroundStyle(theme.colors.primary)
                            Text(reading.values[index], format: .number).monospacedDigit().foregroundStyle(theme.colors.secondary)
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
            ReadingLabels(theme: theme, label: configuration.label, value: configuration.currentValueLabel, role: role).column
        }.spoken(configuration)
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
                    tint: AnyShapeStyle(.theme(theme.progress.taskTint)))
                ReadingLabels(theme: theme, label: configuration.label, value: configuration.currentValueLabel, role: .callout).column.firstTextMidlineGuide(role: firstRole)
            }.spoken(configuration)
            Spacer(minLength: theme.spacing.sm)
            onCancel.map { cancel in IconButton(Text(.cancel), icon: .system(theme.progress.cancelSymbol), action: cancel).font(theme.typography.caption) }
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
                case let fraction?: MeterFill(options: options, fraction: fraction, tint: tint, size: size, restarts: restarts)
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
        let labels = ReadingLabels(theme: theme, label: label, value: value, role: MeterStyle.labelRole(for: controlSize), status: reached)
        let row = labels.row(stacking: prefersStackedText)
        let stacked = VStack(alignment: .leading, spacing: theme.spacing.xs) {
            row
            track
        }
        Group {
            switch (labelsVisibility, options.edge.isHorizontal, options.labels) {
            case (.hidden, _, _): track
            case (_, false, _):
                VStack(spacing: theme.spacing.xs) {
                    track
                    row.fixedSize()
                }
            case (_, true, .inline) where !prefersStackedText:
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.sm) {
                        labels.renderedLabel
                        track
                        labels.readingValue(role: labels.role)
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
    var restarts = false

    @Environment(\.theme.progress) private var metrics
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        let (edge, form, reading) = (options.edge, options.form, fraction ?? 1)
        let (length, thickness) = edge.oriented(size.width, size.height)
        let filled = reading >= 1 ? length : min(length, max(reading > 0 ? thickness : 0, (length * (reading.nonnegativeFinite ?? 0)).rounded(toPixel: pixelLength)))
        let (width, height) = edge.oriented(filled, thickness)
        let dash = fraction != nil && options.currency == .previous ? metrics.previousDash.compactMap(\.positiveFinite) : []
        CenterLine(isHorizontal: edge.isHorizontal).stroke(tint, style: StrokeStyle(lineWidth: thickness, lineCap: form == .track && dash.isEmpty ? .round : .butt, dash: dash)).clipShape(form.outline)
            .frame(width: width, height: height).motionAnimation(restarts && fraction == 0 ? .instant : metrics.timing, value: fraction, fallback: .cut)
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

@MainActor private struct ReadingLabels<Label: View, Value: View> {
    let theme: Theme
    let label: Label?
    let value: Value?
    let role: Typography.Role
    var valueTone = SolvedColorScheme.Role.secondary
    var status: SolvedColorScheme.Role?

    var renderedLabel: some View { label?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.primary).firstTextMidlineGuide(role: role) }

    var column: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            renderedLabel
            readingValue(role: .caption)
        }
    }

    @ContentBuilder func row(stacking: Bool) -> some View {
        if stacking {
            column
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                    renderedLabel
                    value == nil && status == nil ? nil : Spacer(minLength: 0)
                    readingValue(role: role)
                }
                column
            }
        }
    }

    func readingValue(role: Typography.Role) -> some View {
        HStack(spacing: theme.spacing.xxs) {
            status.flatMap { role in theme.statusSymbols[role].map { Glyph($0).foregroundStyle(.theme(role)) } }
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
        let depth = max(pixelLength, ((options.thickness?.positiveFinite ?? metrics.trackThickness?.positiveFinite ?? natural) * scale).rounded(toPixel: pixelLength))
        let ideal = metrics.idealTrackWidth?.positiveFinite ?? theme.panels.popoverMinWidth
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
            case let fraction?: arc(length: fraction, turn: 0).motionAnimation(fraction == 0 ? .instant : metrics.timing, value: fraction, fallback: .cut)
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
            .degrees(metrics.ringStartAngle.degrees + 360 * turn))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var meterTrackStyle: AnyShapeStyle = .init(.fill.tertiary) }

extension GaugeStyle where Self == MeterStyle { public static func meter(_ options: MeterOptions = MeterOptions()) -> Self { Self(options: options) } }

extension ProgressViewStyle {
    public static func meter(_ options: MeterOptions = MeterOptions()) -> Self where Self == MeterProgressViewStyle { Self(options: options) }

    public static func segmented<ID>(_ segments: [MeterSegment<ID>], capacity: Double? = nil, showsLegend: Bool = true) -> Self where Self == SegmentedProgressViewStyle<ID> {
        let known = segments.uniqued(on: \.id)
        return Self(segments: known, capacity: capacity, showsLegend: showsLegend)
    }

    public static func ring<Tint: ShapeStyle>(diameter: CGFloat? = nil, lineWidth: CGFloat? = nil, tint: Tint = HierarchicalShapeStyle.primary) -> Self where Self == RingProgressViewStyle {
        Self(diameter: diameter, lineWidth: lineWidth, tint: AnyShapeStyle(tint))
    }

    public static func inlineTask(onCancel: (@MainActor () -> Void)? = nil) -> Self where Self == InlineTaskProgressViewStyle { Self(onCancel: onCancel) }
}

extension ProgressViewStyleConfiguration { fileprivate var fraction: Double? { fractionCompleted.flatMap(\.unitFraction) } }

extension View {
    fileprivate func spoken(_ configuration: ProgressViewStyleConfiguration, options: MeterOptions? = nil) -> some View {
        accessibilityRepresentation {
            switch options {
            case nil: ProgressView(configuration).progressViewStyle(.linear)
            case let options?:
                ProgressView(value: configuration.fraction) {
                    configuration.label
                } currentValueLabel: {
                    configuration.currentValueLabel
                    options.qualifiers(at: configuration.fraction)
                }.progressViewStyle(.linear)
            }
        }.accessibilityAddTraits(options?.currency == .previous ? [] : .updatesFrequently)
    }
}
