internal import Algorithms
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeterLabelLayout: Hashable, Sendable {
    case stacked
    case inline
}

public enum MeterForm: Hashable, Sendable {
    case track
    case rule
}

public enum MeterCurrency: Hashable, Sendable {
    case live
    case previous
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MeterSegment<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let value: Double
    public let tint: AdaptiveColor

    public init(id: ID, title: LocalizedStringResource, value: Double, tint: AdaptiveColor) {
        self.id = id
        self.title = title
        self.value = value.nonnegative
        self.tint = tint
    }
}

public struct MeterInset: Identifiable, Equatable, Sendable {
    public let id: String
    public let value: Double
    public let tint: AdaptiveColor

    public init(id: String, value: Double, tint: AdaptiveColor) {
        self.id = id
        self.value = min(1, value.nonnegative)
        self.tint = tint
    }
}

public struct ProgressMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var trackThickness: CGFloat?
    public var trackCapHeightScale: CGFloat
    public var insetThicknessScale: CGFloat
    public var previousDash: [CGFloat]
    public var idealTrackWidth: CGFloat?
    public var ringLineWidth: CGFloat?
    public var legendSwatchCapHeightScale: CGFloat
    public var indeterminateTrackPeriod: TimeInterval
    public var indeterminateTrackRestPhase: Double
    public var indeterminateTrackSegmentScale: CGFloat
    public var indeterminateRingPeriod: TimeInterval
    public var indeterminateRingArcFraction: Double

    public init(
        trackThickness: CGFloat? = nil, trackCapHeightScale: CGFloat = 0.5, insetThicknessScale: CGFloat = 0.5, previousDash: [CGFloat] = [1, 2], idealTrackWidth: CGFloat? = nil,
        ringLineWidth: CGFloat? = nil, legendSwatchCapHeightScale: CGFloat = 0.5, indeterminateTrackPeriod: TimeInterval = 1.5, indeterminateTrackRestPhase: Double = 0.5,
        indeterminateTrackSegmentScale: CGFloat = 1.0 / 3.0, indeterminateRingPeriod: TimeInterval = 1.2, indeterminateRingArcFraction: Double = 0.28
    ) {
        self.trackThickness = trackThickness?.positive
        self.trackCapHeightScale = trackCapHeightScale.positive ?? 0.5
        self.insetThicknessScale = insetThicknessScale.positive ?? 0.5
        self.previousDash = previousDash.filter { $0.positive != nil }
        self.idealTrackWidth = idealTrackWidth?.positive
        self.ringLineWidth = ringLineWidth?.positive
        self.legendSwatchCapHeightScale = legendSwatchCapHeightScale.positive ?? 0.5
        self.indeterminateTrackPeriod = indeterminateTrackPeriod.positive ?? 1.5
        self.indeterminateTrackRestPhase = indeterminateTrackRestPhase.isFinite ? min(1, max(0, indeterminateTrackRestPhase)) : 0.5
        self.indeterminateTrackSegmentScale = indeterminateTrackSegmentScale.isFinite && indeterminateTrackSegmentScale > 0 ? min(1, indeterminateTrackSegmentScale) : 1.0 / 3.0
        self.indeterminateRingPeriod = indeterminateRingPeriod.positive ?? 1.2
        self.indeterminateRingArcFraction = indeterminateRingArcFraction.isFinite && indeterminateRingArcFraction > 0 ? min(1, indeterminateRingArcFraction) : 0.28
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

private struct MeterOptions {
    let form: MeterForm
    let thickness: CGFloat?
    let tone: Palette.Role
    let insets: [MeterInset]
    let currency: MeterCurrency
    let thresholds: KeyValuePairs<Palette.Role, Double>
    let labels: MeterLabelLayout
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var meterTrackStyle: AnyShapeStyle = .init(.fill.tertiary)
    @Entry public var progressMetrics: ProgressMetrics = .standard
}

extension BinaryFloatingPoint {
    fileprivate var nonnegative: Self { isFinite ? max(0, self) : 0 }

    fileprivate var positive: Self? { isFinite && self > 0 ? self : nil }
}

extension MeterForm {
    fileprivate var outline: AnyShape {
        switch self {
        case .track: AnyShape(Capsule())
        case .rule: AnyShape(Rectangle())
        }
    }
}

extension ProgressViewStyleConfiguration { fileprivate var fraction: Double? { fractionCompleted.flatMap { fraction in fraction.isFinite ? min(1, max(0, fraction)) : nil } } }

extension GaugeStyle where Self == MeterStyle {
    public static func meter(
        _ form: MeterForm = .track, thickness: CGFloat? = nil, tone: Palette.Role = .accent, insets: [MeterInset] = [], currency: MeterCurrency = .live,
        thresholds: KeyValuePairs<Palette.Role, Double> = [:], labels: MeterLabelLayout = .stacked
    ) -> Self { Self(options: MeterOptions(form: form, thickness: thickness?.positive, tone: tone, insets: insets, currency: currency, thresholds: thresholds, labels: labels)) }
}

extension ProgressViewStyle {
    public static func meter(
        _ form: MeterForm = .track, thickness: CGFloat? = nil, tone: Palette.Role = .accent, insets: [MeterInset] = [], currency: MeterCurrency = .live,
        thresholds: KeyValuePairs<Palette.Role, Double> = [:], labels: MeterLabelLayout = .stacked
    ) -> Self where Self == MeterProgressViewStyle {
        Self(options: MeterOptions(form: form, thickness: thickness?.positive, tone: tone, insets: insets, currency: currency, thresholds: thresholds, labels: labels))
    }

    public static func segmented<ID>(_ segments: [MeterSegment<ID>], capacity: Double? = nil, showsLegend: Bool = true) -> Self where Self == SegmentedProgressViewStyle<ID> {
        Self(segments: segments.uniqued(on: \.id), capacity: capacity, showsLegend: showsLegend)
    }

    public static func ring(diameter: CGFloat? = nil, lineWidth: CGFloat? = nil, tone: Palette.Role = .accent) -> Self where Self == RingProgressViewStyle {
        Self(diameter: diameter?.positive, lineWidth: lineWidth?.positive, tone: tone)
    }

    public static func inlineTask(onCancel: (@MainActor () -> Void)? = nil) -> Self where Self == InlineTaskProgressViewStyle { Self(onCancel: onCancel) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            Meter(options: options, fraction: min(1, configuration.value.nonnegative), label: configuration.label, value: configuration.currentValueLabel)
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

    public func makeBody(configuration: Configuration) -> some View { Meter(options: options, fraction: configuration.fraction, label: configuration.label, value: configuration.currentValueLabel) }
}

public struct SegmentedProgressViewStyle<ID: Hashable & Sendable>: ProgressViewStyle {
    let segments: [MeterSegment<ID>]
    let capacity: Double?
    let showsLegend: Bool

    @Environment(\.theme) private var theme
    @Environment(\.progressMetrics) private var metrics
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
            MeterTrack(form: .track, thickness: nil) { size in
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
    let tone: Palette.Role

    @Environment(\.theme) private var theme
    @Environment(\.progressMetrics) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext

    public func makeBody(configuration: Configuration) -> some View {
        let role = MeterStyle.labelRole(for: controlSize)
        let size = diameter ?? (theme.typography.font(for: role).resolve(in: fontContext).pointSize + theme.spacing.sm)
        HStack(spacing: theme.spacing.sm) {
            ProgressRing(fraction: configuration.fraction, diameter: size, lineWidth: lineWidth ?? metrics.ringLineWidth ?? theme.spacing.xxs, tone: tone)
            ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .vertical, role: role)
        }
    }
}

public struct InlineTaskProgressViewStyle: ProgressViewStyle {
    let onCancel: (@MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.progressMetrics) private var metrics
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public func makeBody(configuration: Configuration) -> some View {
        let firstRole: Typography.Role = configuration.label == nil && configuration.currentValueLabel != nil ? .caption : .callout
        let strokeWidth = metrics.ringLineWidth ?? theme.spacing.xxs
        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            ProgressRing(
                fraction: configuration.fraction, diameter: theme.typography.opticalCapHeight(for: firstRole, in: fontResolutionContext) + 2 * strokeWidth, lineWidth: strokeWidth, tone: .accent)
            ReadingLabels(label: configuration.label, value: configuration.currentValueLabel, axis: .vertical, role: .callout).firstTextMidlineGuide(role: firstRole)
            Spacer(minLength: theme.spacing.sm)
            onCancel.map { cancel in
                Button(LocalizedStringResource("Cancel", bundle: .module), systemImage: "xmark", action: cancel).labelStyle(.iconOnly).font(theme.typography.caption).buttonStyle(.borderless).help(
                    Text("Cancel", bundle: .module))
            }
        }.accessibilityElement(children: .contain)
    }
}

private struct Meter<Label: View, Value: View>: View {
    let options: MeterOptions
    let fraction: Double?
    let label: Label?
    let value: Value?

    @Environment(\.theme) private var theme
    @Environment(\.progressMetrics) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.labelsVisibility) private var labelsVisibility

    private var tone: AdaptiveColor {
        let reached = fraction.flatMap { fraction in options.thresholds.filter { _, threshold in (0...fraction).contains(threshold) }.max { lhs, rhs in lhs.value < rhs.value } }
        return theme.colors[reached?.key ?? options.tone]
    }

    var body: some View {
        let track = VStack(spacing: theme.spacing.xxs * metrics.insetThicknessScale) {
            MeterTrack(form: options.form, thickness: options.thickness) { size in
                switch fraction {
                case let fraction?: MeterFill(form: options.form, currency: options.currency, fraction: fraction, tint: tone, size: size)
                case nil:
                    AmbientCycle(period: metrics.indeterminateTrackPeriod, rest: metrics.indeterminateTrackRestPhase) { phase in
                        let markWidth = min(size.width, max(size.width * metrics.indeterminateTrackSegmentScale, size.height))
                        MeterFill(form: options.form, currency: .live, fraction: 1, tint: tone, size: CGSize(width: markWidth, height: size.height)).offset(
                            x: ((size.width + markWidth) * phase - markWidth) * (layoutDirection == .rightToLeft ? -1 : 1))
                    }
                }
            }
            ForEach(options.insets) { inset in
                MeterTrack(form: options.form, thickness: options.thickness, scale: metrics.insetThicknessScale) { size in
                    MeterFill(form: options.form, currency: options.currency, fraction: inset.value, tint: inset.tint, size: size)
                }.environment(\.meterTrackStyle, AnyShapeStyle(.clear))
            }
        }.motionAnimation(.snappy, value: [fraction] + options.insets.map(\.value), fallback: .cut).accessibilityHidden(true)
        let labels = ReadingLabels(label: label, value: value, axis: .horizontal, role: MeterStyle.labelRole(for: controlSize))
        let stacked = VStack(alignment: .leading, spacing: theme.spacing.xs) {
            labels
            track
        }
        switch (labelsVisibility, options.labels) {
        case (.hidden, _): track
        case (_, .inline) where !dynamicTypeSize.isAccessibilitySize:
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

private struct MeterFill: View {
    let form: MeterForm
    let currency: MeterCurrency
    let fraction: Double
    let tint: AdaptiveColor
    let size: CGSize

    @Environment(\.progressMetrics) private var metrics
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        let edge = max(fraction > 0 ? size.height : 0, VerticalTextMetrics.snappedToPixel(size.width * fraction, pixelLength: pixelLength))
        let dash = currency == .previous ? metrics.previousDash : []
        HorizontalLine().stroke(tint, style: StrokeStyle(lineWidth: size.height, lineCap: form == .track && dash.isEmpty ? .round : .butt, dash: dash)).clipShape(form.outline).frame(
            width: fraction == 1 ? size.width : min(edge, size.width))
    }
}

private struct HorizontalLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        }
    }
}

private struct ReadingLabels<Label: View, Value: View>: View {
    let label: Label?
    let value: Value?
    let axis: Axis
    let role: Typography.Role
    var valueTone = Palette.Role.secondary

    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var layoutAxis: Axis { dynamicTypeSize.isAccessibilitySize ? .vertical : axis }

    var renderedLabel: some View { label?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.primary).firstTextMidlineGuide(role: role) }

    var renderedValue: some View { readingValue(role: layoutAxis == .vertical ? .caption : role) }

    @ViewBuilder var body: some View {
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
                    value.map { _ in Spacer(minLength: 0) }
                    renderedValue
                }
                vertical
            }
        }
    }

    private func readingValue(role: Typography.Role) -> some View {
        value?.font(theme.typography.font(for: role)).monospacedDigit().foregroundStyle(theme.colors[valueTone]).contentTransition(.opacity)
    }
}

private struct MeterTrack<Fill: View>: View {
    let form: MeterForm
    let thickness: CGFloat?
    var scale: CGFloat = 1
    @ContentBuilder let fill: (CGSize) -> Fill

    @Environment(\.theme) private var theme
    @Environment(\.progressMetrics) private var metrics
    @Environment(\.meterTrackStyle) private var trackStyle
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.effectiveColorSchemeContrast) private var contrast

    private var natural: CGFloat {
        switch form {
        case .track: theme.typography.opticalCapHeight(for: MeterStyle.labelRole(for: controlSize), in: fontContext) * metrics.trackCapHeightScale
        case .rule: theme.spacing.xxs
        }
    }

    var body: some View {
        let height = max(pixelLength, VerticalTextMetrics.snappedToPixel((thickness ?? metrics.trackThickness ?? natural) * scale, pixelLength: pixelLength))
        GeometryReader { geometry in fill(geometry.size).frame(maxWidth: .infinity, alignment: .leading) }.background(alignment: .bottom) {
            Rectangle().fill(trackStyle).frame(height: form == .track ? nil : hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast))
        }.clipShape(form.outline).frame(idealWidth: metrics.idealTrackWidth ?? theme.spacing.xxl * 4).frame(height: height)
    }
}

private struct ProgressRing: View {
    let fraction: Double?
    let diameter: CGFloat
    let lineWidth: CGFloat
    let tone: Palette.Role

    @Environment(\.theme) private var theme
    @Environment(\.progressMetrics) private var metrics
    @Environment(\.meterTrackStyle) private var trackStyle
    @Environment(\.pixelLength) private var pixelLength

    private var strokeWidth: CGFloat { min(diameter / 2, max(pixelLength, lineWidth)) }

    var body: some View {
        ZStack {
            Circle().strokeBorder(trackStyle, lineWidth: strokeWidth)
            switch fraction {
            case let fraction?: arc(length: fraction, turn: 0).motionAnimation(.snappy, value: fraction, fallback: .cut)
            case nil: AmbientCycle(period: metrics.indeterminateRingPeriod, rest: 0) { phase in arc(length: metrics.indeterminateRingArcFraction, turn: phase) }
            }
        }.frame(width: diameter, height: diameter)
    }

    private func arc(length: Double, turn: Double) -> some View {
        Circle().inset(by: strokeWidth / 2).trim(from: 0, to: length).stroke(theme.colors[tone], style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)).rotationEffect(.degrees(360 * turn - 90))
    }
}

private struct AmbientCycle<Content: View>: View {
    let period: TimeInterval
    let rest: Double
    @ContentBuilder let content: (Double) -> Content

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.windowObserver) private var windowObserver
    @State private var start = ContinuousClock.now

    var body: some View {
        let windowPaused = windowObserver.map { observer in !observer.isVisible || observer.isOccluded || observer.isMiniaturized } ?? false
        let paused = renderActivity.isPaused || windowPaused || !motionPolicy.permitsAmbientMotion
        TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: paused)) { _ in
            let elapsed = start.duration(to: .now) / .seconds(1)
            content(paused ? rest : (elapsed / period + rest).truncatingRemainder(dividingBy: 1))
        }.onChange(of: paused) { start = .now }
    }
}
