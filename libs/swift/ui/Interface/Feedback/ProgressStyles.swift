internal import Algorithms
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONFIGURATION]

public enum MeterLabelLayout: Hashable, Sendable {
    case stacked
    case inline
}

public enum MeterForm: Hashable, Sendable {
    case track
    case rule
}

extension MeterForm {
    fileprivate var outline: AnyShape {
        switch self {
        case .track: AnyShape(Capsule())
        case .rule: AnyShape(Rectangle())
        }
    }
}

public enum MeterCurrency: Hashable, Sendable {
    case live
    case previous
}

@MemberwiseInit(.public) public struct MeterSegment<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let value: Double
    public let tint: AdaptiveColor
}

@MemberwiseInit(.public) public struct MeterInset: Identifiable, Equatable, Sendable {
    public let id: String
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

struct MeterOptions {
    let form: MeterForm
    let edge: Edge
    let thickness: CGFloat?
    let tint: AnyShapeStyle
    let insets: [MeterInset]
    let currency: MeterCurrency
    let thresholds: KeyValuePairs<SolvedColorScheme.Role, Double>
    let labels: MeterLabelLayout

    func threshold(reachedBy fraction: Double) -> SolvedColorScheme.Role? {
        thresholds.filter { _, threshold in threshold >= 0 && threshold <= fraction }.max { lhs, rhs in lhs.value < rhs.value }?.key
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
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            Meter(options: options, fraction: min(1, configuration.value.nonnegative), restarts: false, label: configuration.label, value: configuration.currentValueLabel)
            switch (configuration.minimumValueLabel, configuration.maximumValueLabel) {
            case (nil, nil): EmptyView()
            case (let minimum, let maximum):
                HStack(alignment: .firstTextBaseline) {
                    minimum
                    Spacer(minLength: theme.spacing.sm)
                    maximum
                }.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary)
            }
        }
    }
}

public struct MeterProgressViewStyle: ProgressViewStyle {
    fileprivate let options: MeterOptions

    public func makeBody(configuration: Configuration) -> some View {
        Meter(options: options, fraction: configuration.fraction, restarts: true, label: configuration.label, value: configuration.currentValueLabel)
    }
}

struct MeterReading: Equatable, Sendable {
    let values: [Double]
    let capacity: Double?
    let total: Double

    init(values: [Double], capacity: Double? = nil) {
        self.values = values.map(\.nonnegative)
        self.capacity = capacity.flatMap { limit in limit.isFinite && limit >= 0 ? limit : nil }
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
        let filled = (totalPixels.nonnegative.rounded(.down) * fill).rounded()
        let scale = total.isFinite ? 1 : values.max() ?? 1
        let weights = values.map { $0 / scale }
        let weight = max(weights.reduce(0, +), .leastNonzeroMagnitude)
        return weights.reductions(+).map { running in (filled * min(1, running / weight)).rounded() }
    }
}

public struct SegmentedProgressViewStyle<ID: Hashable & Sendable>: ProgressViewStyle {
    let segments: [MeterSegment<ID>]
    let capacity: Double?
    let showsLegend: Bool

    @Environment(\.theme) private var theme
    @Environment(\.theme.progress) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.fontResolutionContext) private var fontContext

    public func makeBody(configuration: Configuration) -> some View {
        let reading = MeterReading(values: segments.map(\.value), capacity: capacity)
        let includesVisibleLegend = showsLegend || differentiateWithoutColor
        let role = MeterStyle.labelRole(for: controlSize)
        let size = max(pixelLength, theme.typography.opticalCapHeight(for: .caption, in: fontContext) * metrics.legendSwatchCapHeightScale)
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .horizontal, role: role, valueTone: reading.isOverCapacity ? .warning : .secondary)
            reading.capacity.flatMap { limit in
                reading.isOverCapacity
                    ? Label {
                        Text("\(Text(reading.total, format: .number)) of \(Text(limit, format: .number))", bundle: .module)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                    }.font(theme.typography.caption).foregroundStyle(theme.colors.warning).accessibilityElement(children: .combine).accessibilityValue(Text(.warning)) : nil
            }
            MeterTrack(form: .track, edge: .leading, thickness: nil) { size in
                let ends = reading.pixelBoundaries(totalPixels: size.width / pixelLength)
                HStack(spacing: 0) {
                    ForEach(Array(zip(segments, zip([0] + ends, ends))), id: \.0.id) { segment, span in
                        Rectangle().fill(segment.tint).frame(width: (span.1 - span.0) * pixelLength).overlay(alignment: .leading) {
                            Rectangle().fill(.background).frame(width: differentiateWithoutColor && span.0 > 0 && span.1 - span.0 >= 2 ? pixelLength : 0)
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
    @Environment(\.theme.progress) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext

    public func makeBody(configuration: Configuration) -> some View {
        let role = MeterStyle.labelRole(for: controlSize)
        let size = diameter ?? (theme.typography.font(for: role).resolve(in: fontContext).pointSize + theme.spacing.sm)
        HStack(spacing: theme.spacing.sm) {
            ProgressRing(fraction: configuration.fraction, diameter: size, lineWidth: lineWidth ?? metrics.ringLineWidth ?? theme.spacing.xxs, tint: tint)
            ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .vertical, role: role)
        }.spoken(as: configuration.fraction, label: configuration.label, value: configuration.currentValueLabel)
    }
}

public struct InlineTaskProgressViewStyle: ProgressViewStyle {
    let onCancel: (@MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.theme.progress) private var metrics
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public func makeBody(configuration: Configuration) -> some View {
        let firstRole: Typography.Role = configuration.label == nil && configuration.currentValueLabel != nil ? .caption : .callout
        let strokeWidth = metrics.ringLineWidth ?? theme.spacing.xxs
        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
                ProgressRing(
                    fraction: configuration.fraction, diameter: theme.typography.opticalCapHeight(for: firstRole, in: fontResolutionContext) + 2 * strokeWidth, lineWidth: strokeWidth,
                    tint: AnyShapeStyle(.theme(.accent)))
                ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .vertical, role: .callout).firstTextMidlineGuide(role: firstRole)
            }.spoken(as: configuration.fraction, label: configuration.label, value: configuration.currentValueLabel)
            Spacer(minLength: theme.spacing.sm)
            onCancel.map { cancel in
                Button(LocalizedStringResource("Cancel", bundle: .module), systemImage: "xmark", action: cancel).labelStyle(.iconOnly).font(theme.typography.caption).buttonStyle(.borderless).help(
                    Text("Cancel", bundle: .module))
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
    @Environment(\.theme.progress) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.prefersStackedText) private var prefersStackedText
    @Environment(\.labelsVisibility) private var labelsVisibility

    var body: some View {
        let reached = fraction.flatMap(options.threshold(reachedBy:))
        let tint = reached.map { AnyShapeStyle(.theme($0)) } ?? options.tint
        let track = VStack(spacing: theme.spacing.xxs * metrics.insetThicknessScale) {
            MeterTrack(form: options.form, edge: options.edge, thickness: options.thickness) { size in
                switch fraction {
                case let fraction?: MeterFill(form: options.form, edge: options.edge, currency: options.currency, fraction: fraction, tint: tint, size: size)
                case nil:
                    AmbientCycle(period: metrics.indeterminateTrackPeriod, rest: metrics.indeterminateTrackRestPhase) { phase in
                        IndeterminateMark(form: options.form, edge: options.edge, tint: tint, size: size, scale: metrics.indeterminateTrackSegmentScale, phase: phase)
                    } still: {
                        MeterFill(form: options.form, edge: options.edge, currency: .live, fraction: 1, tint: tint, size: size)
                    }
                }
            }
            ForEach(options.insets) { inset in
                MeterTrack(form: options.form, edge: options.edge, thickness: options.thickness, scale: metrics.insetThicknessScale) { size in
                    MeterFill(form: options.form, edge: options.edge, currency: options.currency, fraction: inset.value, tint: AnyShapeStyle(inset.tint), size: size)
                }.environment(\.meterTrackStyle, AnyShapeStyle(.clear))
            }
        }.motionAnimation(restarts && fraction == 0 ? .instant : .snappy, value: [fraction] + options.insets.map(\.value), fallback: .cut)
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
        }.spoken(as: fraction, label: label, value: value, status: reached)
    }
}

private struct MeterFill: View {
    let form: MeterForm
    let edge: Edge
    let currency: MeterCurrency
    let fraction: Double
    let tint: AnyShapeStyle
    let size: CGSize

    @Environment(\.theme.progress) private var metrics
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        let (length, thickness) = edge.oriented(size.width, size.height)
        let filled = fraction >= 1 ? length : min(length, max(fraction > 0 ? thickness : 0, (length * fraction.nonnegative).rounded(toPixel: pixelLength)))
        let (width, height) = edge.oriented(filled, thickness)
        let dash = currency == .previous ? metrics.previousDash : []
        CenterLine(isHorizontal: edge.isHorizontal).stroke(tint, style: StrokeStyle(lineWidth: thickness, lineCap: form == .track && dash.isEmpty ? .round : .butt, dash: dash)).clipShape(form.outline)
            .frame(width: width, height: height)
    }
}

struct IndeterminateMark: View {
    let form: MeterForm
    let edge: Edge
    let tint: AnyShapeStyle
    let size: CGSize
    let scale: CGFloat
    let phase: Double

    var body: some View {
        let (length, thickness) = edge.oriented(size.width, size.height)
        let mark = min(length, max(length * scale, thickness))
        let (width, height) = edge.oriented(mark, thickness)
        let travelled = ((length + mark) * phase - mark) * (edge == .leading || edge == .top ? 1 : -1)
        let (x, y) = edge.oriented(travelled, 0)
        MeterFill(form: form, edge: edge, currency: .live, fraction: 1, tint: tint, size: CGSize(width: width, height: height)).offset(x: x, y: y)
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
            status.flatMap { role in role.status.symbol.map { Image(systemName: $0).foregroundStyle(.theme(role)) } }
            value?.monospacedDigit().foregroundStyle(theme.colors[valueTone]).contentTransition(.opacity)
        }.font(theme.typography.font(for: role))
    }
}

private struct MeterTrack<Fill: View>: View {
    let form: MeterForm
    let edge: Edge
    let thickness: CGFloat?
    var scale: CGFloat = 1
    @ContentBuilder let fill: (CGSize) -> Fill

    @Environment(\.theme) private var theme
    @Environment(\.theme.progress) private var metrics
    @Environment(\.meterTrackStyle) private var trackStyle
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.hairlineWidth) private var hairline

    private var natural: CGFloat {
        switch form {
        case .track: theme.typography.opticalCapHeight(for: MeterStyle.labelRole(for: controlSize), in: fontContext) * metrics.trackCapHeightScale
        case .rule: theme.spacing.xxs
        }
    }

    var body: some View {
        let depth = max(pixelLength, ((thickness ?? metrics.trackThickness ?? natural) * scale).rounded(toPixel: pixelLength))
        let ideal = metrics.idealTrackWidth ?? theme.spacing.xxl * 4
        let (width, height) = edge.oriented(CGFloat?.none, depth)
        let (idealWidth, idealHeight) = edge.oriented(ideal, CGFloat?.none)
        let (ruleWidth, ruleHeight) = edge.oriented(CGFloat?.none, form == .track ? nil : hairline)
        GeometryReader { geometry in fill(geometry.size).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge.alignment) }.background(alignment: edge.isHorizontal ? .bottom : .leading) {
            Rectangle().fill(trackStyle).frame(width: ruleWidth, height: ruleHeight)
        }.clipShape(form.outline).frame(idealWidth: idealWidth, idealHeight: idealHeight).frame(width: width, height: height)
    }
}

private struct ProgressRing: View {
    let fraction: Double?
    let diameter: CGFloat
    let lineWidth: CGFloat
    let tint: AnyShapeStyle

    @Environment(\.theme) private var theme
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
        Circle().inset(by: strokeWidth / 2).trim(from: 0, to: length).stroke(tint, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)).rotationEffect(.degrees(360 * turn - 90))
    }
}

struct AmbientCycle<Content: View, Still: View>: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.theme.progress.reducedOpacity) private var reducedOpacity

    let period: TimeInterval
    var rest: Double = 0
    @ContentBuilder let content: (Double) -> Content
    @ContentBuilder let still: () -> Still

    var body: some View {
        switch (motionPolicy, renderActivity.isPaused) {
        case (.system, false): PhaseAnimator([0.0, 1.0], content: content) { phase in phase == 1 ? .linear(duration: period) : nil }.id(period)
        case (.reduced, false):
            PhaseAnimator([1.0, reducedOpacity]) { opacity in
                still().opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: period / 2)
            }.id(period)
        case (.system, true): content(rest)
        case (.reduced, true), (.disabled, _): still()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var meterTrackStyle: AnyShapeStyle = .init(.fill.tertiary) }

extension BinaryFloatingPoint { fileprivate var nonnegative: Self { isFinite ? max(0, self) : 0 } }

extension ProgressViewStyleConfiguration { fileprivate var fraction: Double? { fractionCompleted.flatMap { fraction in fraction.isFinite ? min(1, max(0, fraction)) : nil } } }

extension Edge {
    fileprivate var isHorizontal: Bool { self == .leading || self == .trailing }

    fileprivate var alignment: Alignment {
        switch self {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom: .bottom
        }
    }

    fileprivate func oriented<Length>(_ length: Length, _ thickness: Length) -> (Length, Length) { isHorizontal ? (length, thickness) : (thickness, length) }
}

extension View {
    fileprivate func spoken(as fraction: Double?, label: (some View)?, value: (some View)?, status: SolvedColorScheme.Role? = nil) -> some View {
        accessibilityRepresentation {
            ProgressView(value: fraction) {
                label
            } currentValueLabel: {
                value
                status?.status.label.map { Text($0) }
            }.progressViewStyle(.linear)
        }.accessibilityAddTraits(.updatesFrequently)
    }
}

extension GaugeStyle where Self == MeterStyle {
    public static func meter<Tint: ShapeStyle>(
        _ form: MeterForm = .track, from edge: Edge = .leading, thickness: CGFloat? = nil, tint: Tint = SolvedColorScheme.Role.accent, insets: [MeterInset] = [], currency: MeterCurrency = .live,
        thresholds: KeyValuePairs<SolvedColorScheme.Role, Double> = [:], labels: MeterLabelLayout = .stacked
    ) -> Self { Self(options: MeterOptions(form: form, edge: edge, thickness: thickness, tint: AnyShapeStyle(tint), insets: insets, currency: currency, thresholds: thresholds, labels: labels)) }
}

extension ProgressViewStyle {
    public static func meter<Tint: ShapeStyle>(
        _ form: MeterForm = .track, from edge: Edge = .leading, thickness: CGFloat? = nil, tint: Tint = SolvedColorScheme.Role.accent, insets: [MeterInset] = [], currency: MeterCurrency = .live,
        thresholds: KeyValuePairs<SolvedColorScheme.Role, Double> = [:], labels: MeterLabelLayout = .stacked
    ) -> Self where Self == MeterProgressViewStyle {
        Self(options: MeterOptions(form: form, edge: edge, thickness: thickness, tint: AnyShapeStyle(tint), insets: insets, currency: currency, thresholds: thresholds, labels: labels))
    }

    public static func segmented<ID>(_ segments: [MeterSegment<ID>], capacity: Double? = nil, showsLegend: Bool = true) -> Self where Self == SegmentedProgressViewStyle<ID> {
        Self(segments: segments.uniqued(on: \.id), capacity: capacity, showsLegend: showsLegend)
    }

    public static func ring<Tint: ShapeStyle>(diameter: CGFloat? = nil, lineWidth: CGFloat? = nil, tint: Tint = HierarchicalShapeStyle.primary) -> Self where Self == RingProgressViewStyle {
        Self(diameter: diameter, lineWidth: lineWidth, tint: AnyShapeStyle(tint))
    }

    public static func inlineTask(onCancel: (@MainActor () -> Void)? = nil) -> Self where Self == InlineTaskProgressViewStyle { Self(onCancel: onCancel) }
}
